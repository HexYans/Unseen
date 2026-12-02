import AppKit

/// Global AppKit coordinates for the document preview and automatic wheel button.
struct ScrollPreviewPlacement: Equatable {
    let frame: CGRect
    let onLeft: Bool
    let insetInSelection: Bool
    let divisor: Int
    let control: CGRect
    var alignsToRightEdge: Bool { onLeft || insetInSelection }
    var cardSize: CGSize { frame.size }

    static func make(region: CGRect, screen: CGRect) -> Self {
        // MXClipView.drawScrollView picks a side first, then attempts three
        // discrete widths. A right-half selection, including the midpoint,
        // puts the preview at its left.
        let onLeft = region.midX >= screen.midX
        let gap: CGFloat = 10
        let room = (onLeft ? region.minX - screen.minX : screen.maxX - region.maxX) - gap
        let divisor = [1, 2, 4].first { region.width / CGFloat($0) <= room } ?? 4
        let width = region.width / CGFloat(divisor)
        let inset = width > room
        let x: CGFloat
        if inset { x = region.maxX - gap - width }
        else if onLeft { x = region.minX - gap - width }
        else { x = region.maxX + gap }
        let y = region.minY + (inset ? gap : 0)
        let height = max(1, screen.maxY - region.minY - 25)
        let usable = screen.insetBy(dx: 4, dy: 4)
        let buttonSize = ScrollWheelButton.buttonSize
        var buttonY = region.midY - buttonSize.height / 2
        if region.height < 72 {
            // Preserve a wheel target for very short selections.
            buttonY = region.maxY + gap + buttonSize.height <= usable.maxY
                ? region.maxY + gap : region.minY - gap - buttonSize.height
        }
        let control = CGRect(
            x: min(max(region.midX - buttonSize.width / 2, usable.minX), usable.maxX - buttonSize.width).rounded(),
            y: min(max(buttonY, usable.minY), usable.maxY - buttonSize.height).rounded(),
            width: buttonSize.width, height: buttonSize.height
        )
        return Self(frame: CGRect(x: x, y: y, width: width, height: height), onLeft: onLeft, insetInSelection: inset, divisor: divisor, control: control)
    }
}

/// The thumbnail has exactly the aspect of the stitched document, with a fixed
/// bottom edge. Both ends remain visible when the document exceeds its lane.
@MainActor
final class ScrollPreviewPod: NSView {
    enum Phase: Equatable { case empty, capturing, finished }
    struct Review {
        let annotations: [Annotation]
        let size: CGSize
        let visibleRows: Range<CGFloat>
    }

    var review: Review? { didSet { if phase == .finished { needsDisplay = true } } }
    private let documentLayer = CALayer()
    private var imageLayers: [CALayer] = []
    var isResumable = false
    var onNavigateDocument: ((CGFloat) -> Void)?
    var onDrawnSizeChange: ((CGSize) -> Void)?
    private(set) var preview: ScrollPreviewFrame?
    private(set) var phase: Phase = .empty
    private(set) var cardSize = CGSize(width: 200, height: 320)
    private(set) var innerEdgeOnRight = false

    var bandCardSize: CGSize { cardSize }
    nonisolated static func bandSize(forCardSize size: CGSize, backingScale: CGFloat = 1) -> CGSize {
        let scale = max(1, backingScale)
        return CGSize(width: max(1, ceil(size.width * scale)), height: max(1, ceil(size.height * scale)))
    }

    var contentHeight: CGFloat {
        guard let preview else { return 0 }
        return preview.documentSize.height * cardSize.width / preview.documentSize.width
    }
    var scale: CGFloat { contentHeight > cardSize.height ? cardSize.height / contentHeight : 1 }
    var isFrozen: Bool { contentHeight >= cardSize.height - 0.5 }
    var drawnCardSize: CGSize {
        guard preview != nil else { return .zero }
        return CGSize(width: max(1, cardSize.width * scale), height: max(1, min(cardSize.height, contentHeight)))
    }
    var cardRect: CGRect {
        let size = drawnCardSize
        return CGRect(x: innerEdgeOnRight ? max(0, bounds.width - size.width) : 0, y: 0,
                      width: size.width, height: size.height)
    }
    var imageRect: CGRect { cardRect }

    init() {
        super.init(frame: .zero)
        documentLayer.anchorPoint = CGPoint(x: 0, y: 1)
        documentLayer.masksToBounds = false
        wantsLayer = true
        setAccessibilityRole(.image)
        setAccessibilityLabel("长截图预览")
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func makeBackingLayer() -> CALayer {
        let backing = super.makeBackingLayer()
        backing.addSublayer(documentLayer)
        return backing
    }

    func configure(cardSize: CGSize, innerEdgeOnRight: Bool) {
        guard self.cardSize != cardSize || self.innerEdgeOnRight != innerEdgeOnRight else { return }
        self.cardSize = cardSize
        self.innerEdgeOnRight = innerEdgeOnRight
        onDrawnSizeChange?(cardSize)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        positionDocument()
        CATransaction.commit()
    }

    private func positionDocument() {
        guard let preview else { return }
        let source = preview.documentSize
        let rect = imageRect
        documentLayer.bounds = CGRect(x: 0, y: -source.height, width: source.width, height: source.height)
        documentLayer.position = CGPoint(x: rect.minX, y: rect.maxY)
        documentLayer.setAffineTransform(CGAffineTransform(scaleX: rect.width / source.width,
                                                           y: rect.height / source.height))
    }

    func update(preview: ScrollPreviewFrame?, phase: Phase, autoScrolling: Bool) {
        guard self.preview !== preview || self.phase != phase else { return }
        self.preview = preview
        let phaseChanged = self.phase != phase
        self.phase = phase
        if phaseChanged { toolTip = phase == .finished ? "点按缩略图定位" : nil }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let documentWidth = preview?.documentSize.width ?? 0
        let pieces = phase == .finished ? [] : preview?.pieces ?? []
        while imageLayers.count > pieces.count { imageLayers.removeLast().removeFromSuperlayer() }
        for (index, piece) in pieces.enumerated() {
            if index == imageLayers.count {
                let layer = CALayer()
                layer.contentsGravity = .resize
                layer.allowsEdgeAntialiasing = false
                imageLayers.append(layer)
                documentLayer.addSublayer(layer)
            }
            let layer = imageLayers[index]
            if (layer.contents as AnyObject?) !== piece.image { layer.contents = piece.image }
            // A fixed source-space top edge lets frozen strips keep their
            // positions when the stitched height or its on-screen scale changes.
            let tile = CGRect(x: 0, y: -CGFloat(piece.top + piece.rows),
                              width: documentWidth, height: CGFloat(piece.rows))
            if layer.frame != tile { layer.frame = tile }
        }
        documentLayer.isHidden = pieces.isEmpty
        positionDocument()
        CATransaction.commit()
        if phaseChanged || phase == .finished || window == nil { needsDisplay = true }
    }

    func reset() {
        review = nil
        isResumable = false
        update(preview: nil, phase: .empty, autoScrolling: false)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let preview, let context = NSGraphicsContext.current?.cgContext else { return }
        let rect = imageRect
        // Onscreen, live pixels are retained by the compositor. Detached test
        // views render the same strips into their bitmap graphics context.
        guard phase == .finished || window == nil else { return }
        context.interpolationQuality = .high
        let source = preview.documentSize
        let sy = rect.height / source.height
        for piece in preview.pieces {
            let top = rect.maxY - CGFloat(piece.top) * sy
            let bottom = rect.maxY - CGFloat(piece.top + piece.rows) * sy
            context.draw(piece.image, in: CGRect(x: rect.minX, y: bottom, width: rect.width, height: top - bottom))
        }
        guard phase == .finished, let review, review.size.width > 0, review.size.height > 0,
              let renderedDocument = preview.pieces.first?.image else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: rect)
        let scale = rect.width / review.size.width
        context.translateBy(x: rect.minX, y: rect.maxY)
        context.scaleBy(x: scale, y: -rect.height / review.size.height)
        AnnotationRenderer.draw(review.annotations, in: context, renderSize: review.size, scale: 1,
                                mosaic: .flattening(image: renderedDocument, scale: scale))
        if !review.visibleRows.isEmpty, review.visibleRows.upperBound - review.visibleRows.lowerBound < review.size.height {
            context.setStrokeColor(NSColor.controlAccentColor.withAlphaComponent(0.8).cgColor)
            context.setLineWidth(1 / scale)
            context.stroke(CGRect(x: 0, y: review.visibleRows.lowerBound, width: review.size.width,
                                  height: review.visibleRows.upperBound - review.visibleRows.lowerBound))
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, phase == .finished, imageRect.contains(convert(point, from: superview)) else { return nil }
        return self
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        let rect = imageRect
        let point = convert(event.locationInWindow, from: nil)
        if phase == .finished, rect.height > 0, rect.contains(point) {
            onNavigateDocument?(min(1, max(0, (rect.maxY - point.y) / rect.height)))
        }
    }
}

@MainActor
final class ScrollWheelButton: NSButton {
    nonisolated static let buttonSize = CGSize(width: 92, height: CapsuleControlStyle.height)
    var onPress: (() -> Void)?
    var onWheel: ((NSEvent) -> Void)?
    var isDriving = false {
        didSet { if oldValue != isDriving { updateLabel() } }
    }

    init() {
        super.init(frame: CGRect(origin: .zero, size: Self.buttonSize))
        isBordered = false
        focusRingType = .none
        target = self
        action = #selector(activateWheel)
        updateLabel()
    }

    private func updateLabel() {
        title = isDriving ? "暂停滚动" : "自动滚动"
        setAccessibilityLabel(title)
        let symbol = isDriving ? "pause.fill" : "arrow.down"
        let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
            .applying(.init(paletteColors: [.white]))
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(config)
        needsDisplay = true
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    @objc private func activateWheel() { onPress?() }
    override func scrollWheel(with event: NSEvent) { onWheel?(event) }
    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
                                 xRadius: bounds.height / 2, yRadius: bounds.height / 2)
        NSColor(white: 0.12, alpha: 0.96).setFill()
        shape.fill()
        if isDriving || isHighlighted {
            let tint = isDriving ? NSColor.controlAccentColor : .white
            tint.withAlphaComponent(isHighlighted ? ToolbarInk.hoverFill : 0.3).setFill()
            shape.fill()
        }
        let stroke = isDriving ? NSColor.controlAccentColor.withAlphaComponent(0.85)
            : NSColor.white.withAlphaComponent(CapsuleControlStyle.activeHairline)
        stroke.setStroke()
        shape.lineWidth = 1
        shape.stroke()
        let label = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.white
        ])
        let size = label.size()
        let iconSize: CGFloat = 12
        let gap: CGFloat = 6
        let left = (bounds.width - size.width - iconSize - gap) / 2
        image?.draw(in: CGRect(x: left, y: (bounds.height - iconSize) / 2, width: iconSize, height: iconSize))
        label.draw(at: CGPoint(x: left + iconSize + gap, y: (bounds.height - size.height) / 2))
    }
}

/// Independent windows keep the source application active. The page receives
/// its native wheel events while the small central control takes mouse clicks.
@MainActor
final class ScrollWheelPanelController {
    private let controlPanel: NSPanel
    let button = ScrollWheelButton()
    private let hintPanel: NSPanel
    private let hintLabel = NSTextField(labelWithString: "")
    var onToggleAutoScroll: (() -> Void)?
    var onResume: (() -> Void)?
    var onWheel: ((NSEvent) -> Void)?
    private var wheelGesture: Task<Void, Never>?
    private var placement: ScrollPreviewPlacement?
    private var phase: ScrollPreviewPod.Phase = .empty
    private var resumable = false
    private var active = false

    init() {
        func makePanel() -> NSPanel {
            let panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 1, height: 1),
                                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.level = .init(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
            panel.backgroundColor = .clear
            panel.isOpaque = false
            panel.hasShadow = false
            panel.hidesOnDeactivate = false
            panel.animationBehavior = .none
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            panel.becomesKeyOnlyIfNeeded = true
            ScreenCapture.excludeWindow(panel.windowNumber)
            return panel
        }
        controlPanel = makePanel()
        hintPanel = makePanel()
        controlPanel.contentView = button
        hintPanel.contentView = hintLabel
        hintPanel.ignoresMouseEvents = true
        hintLabel.alignment = .center
        hintLabel.font = .systemFont(ofSize: 12)
        hintLabel.textColor = .white
        hintLabel.drawsBackground = true
        hintLabel.backgroundColor = NSColor(white: 0.12, alpha: 0.96)
        hintLabel.wantsLayer = true
        hintLabel.layer?.cornerRadius = 5
        hintLabel.layer?.masksToBounds = true
        button.onWheel = { [weak self] event in
            guard let self else { return }
            if self.phase == .finished {
                guard self.resumable else { return }
                self.onResume?()
            } else if self.button.isDriving {
                self.onToggleAutoScroll?()
            }
            self.passThroughWheelGesture(event)
        }
        button.onPress = { [weak self] in
            guard let self else { return }
            if self.phase == .finished { self.onResume?() }
            self.onToggleAutoScroll?()
        }
    }

    private func passThroughWheelGesture(_ event: NSEvent) {
        guard wheelGesture == nil else { return }
        controlPanel.ignoresMouseEvents = true
        wheelGesture = Task { @MainActor [weak self] in
            // Once the hand stops scrolling, give the button its clicks back.
            repeat {
                try? await Task.sleep(for: .milliseconds(140))
                guard !Task.isCancelled else { return }
            } while CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .scrollWheel) < 0.14
            self?.wheelGesture = nil
            self?.refreshWindows()
        }
        onWheel?(event)
    }

    func present(placement: ScrollPreviewPlacement) {
        self.placement = placement
        active = true
        refreshWindows()
    }

    func update(phase: ScrollPreviewPod.Phase, autoScrolling: Bool, resumable: Bool = false) {
        guard self.phase != phase || self.resumable != resumable || button.isDriving != autoScrolling else { return }
        self.phase = phase
        self.resumable = resumable
        if button.isDriving != autoScrolling { button.isDriving = autoScrolling }
        refreshWindows()
    }

    func setHint(_ hint: String?) {
        hintLabel.stringValue = hint ?? ""
        button.toolTip = hint
        refreshWindows()
    }

    private func refreshWindows() {
        guard active, let placement else { return }
        func display(_ panel: NSPanel, at frame: CGRect?, interactive: Bool) {
            guard let frame, !frame.isEmpty else { if panel.isVisible { panel.orderOut(nil) }; return }
            if panel.frame != frame { panel.setFrame(frame, display: true) }
            panel.ignoresMouseEvents = !interactive
            if !panel.isVisible { panel.orderFrontRegardless() }
        }
        let hasControl = phase != .finished || resumable
        display(controlPanel, at: hasControl ? placement.control : nil, interactive: wheelGesture == nil)
        let hintWidth = ceil(hintLabel.intrinsicContentSize.width) + 14
        let screen = controlPanel.screen?.frame ?? placement.frame.union(placement.control)
        let hint = CGRect(x: max(screen.minX + 4, min(placement.control.midX - hintWidth / 2, screen.maxX - hintWidth - 4)),
                          y: max(screen.minY + 4, placement.control.minY - 27), width: hintWidth, height: 22)
        display(hintPanel, at: hintLabel.stringValue.isEmpty ? nil : hint, interactive: false)
    }

    func suspend() {
        active = false
        wheelGesture?.cancel()
        wheelGesture = nil
        [controlPanel, hintPanel].forEach { $0.orderOut(nil) }
    }
    func restore() { active = true; refreshWindows() }
    func close() {
        suspend()
        for window in [controlPanel, hintPanel] { ScreenCapture.includeWindow(window.windowNumber) }
    }
}
