import AppKit

enum CaptureToolbarAction: String, CaseIterable {
    case copyKeeping
    case copyClosing
    case save
    case saveAs
    case pin
    case ocr
    case cancel
    /// Region recording only: confirm the box and start the stream. Hidden
    /// from every screenshot / scroll / OCR toolbar; it is not a delivery
    /// action and never closes a capture.
    case record
    case scroll

    var symbol: String {
        switch self {
        case .copyKeeping: "doc.on.doc"
        case .copyClosing: "checkmark"
        case .save: "square.and.arrow.down"
        case .saveAs: "square.and.arrow.down.on.square"
        case .pin: "pin"
        case .ocr: "text.viewfinder"
        case .cancel: "xmark"
        case .record: "record.circle"
        case .scroll: "arrow.up.and.down.square"
        }
    }

    var label: String {
        switch self {
        // iShot 的叫法：拷贝 / 拷贝后退出 / 保存 / 另存为… / 贴图 / OCR。
        case .copyKeeping: "拷贝"
        case .copyClosing: "拷贝后退出"
        case .save: "保存"
        case .saveAs: "另存为…"
        case .pin: "贴图"
        case .ocr: "OCR"
        case .cancel: "取消"
        case .record: "开始录制"
        case .scroll: "长截图"
        }
    }

    /// Only "keep" is non-terminal: it never closes the overlay.
    var keepsOverlayOpen: Bool { self == .copyKeeping }

    static let recordingActions: [CaptureToolbarAction] = [.record]
}

enum CaptureToolbarShadowLevel: Int, CaseIterable {
    case none
    case light
    case medium
    case strong

    var title: String {
        switch self {
        case .none: "无阴影"
        case .light: "轻微"
        case .medium: "中等"
        case .strong: "明显"
        }
    }

    /// Points handed to `AppSettings.captureShadowSize`.
    var size: Double {
        switch self {
        case .none: 0
        case .light: 8
        case .medium: 16
        case .strong: 28
        }
    }

    var isEnabled: Bool { self != .none }

    /// Classify a stored (enabled, size) pair back into a menu choice. The
    /// defaults seed 12 pt with the toggle off, so an untouched install reads
    /// 无阴影; turning the toggle on in 设置 reads 轻微.
    static func level(enabled: Bool, size: Double) -> CaptureToolbarShadowLevel {
        guard enabled else { return .none }
        switch size {
        case ...12: return .light
        case ...22: return .medium
        default: return .strong
        }
    }
}


/// Unseen’s dark floating toolbar, with the capture and scrolling command order shared by the editors.
/// The drawing slots and their keyboard equivalents are independent of the screen scale.
@MainActor
final class CaptureToolbarView: NSView {
    static let width: CGFloat = 526
    static let rowHeight: CGFloat = 40
    static let cornerRadius: CGFloat = 10
    static let buttonSize: CGFloat = 26
    static let pitch: CGFloat = 32
    static let compactTools: [AnnotationTool] = [.rectangle, .ellipse, .line, .arrow, .pencil, .mosaic, .text, .note, .highlighter]
    private static let legacyKey = "captureToolbarAuxRowVisible"

    var onToolSelected: ((AnnotationTool) -> Void)?
    var onUndo: (() -> Void)?
    var onRedo: (() -> Void)?
    var onStyle: (() -> Void)?
    var onAction: ((CaptureToolbarAction) -> Void)?
    var onStepSize: ((CGFloat) -> Void)?
    var onSizeChipTap: (() -> Void)?
    var onShadowLevelChanged: ((CaptureToolbarShadowLevel) -> Void)?
    var onCrosshairToggled: ((Bool) -> Void)?
    var onUserMoved: (() -> Void)?

    var isRecordingMode = false { didSet { needsLayout = true } }
    var isScrollingCapture = false { didSet { needsLayout = true } }
    var canStartScroll = false { didSet { needsLayout = true } }
    private(set) var currentTool: AnnotationTool = .move
    private(set) var userOffset: CGSize = .zero
    private var dragStart: CGPoint?
    private var initialOffset: CGSize = .zero
    private var canUndo = false
    private var canRedo = false
    private var sizeEnabled = true
    private var shadowLevel = CaptureToolbarShadowLevel.none
    private var crosshairOn = true
    private var toolButtons: [AnnotationTool: CaptureToolbarToolButton] = [:]
    private var actionButtons: [CaptureToolbarAction: CaptureToolbarButton] = [:]
    private let undo = CaptureToolbarHistoryButton(isRedo: false)
    private let more = CaptureToolbarIconButton(symbol: "chevron.down", label: "更多")
    private var helpPopover: NSPopover?
    private let help = CaptureToolbarIconButton(symbol: "questionmark.circle", label: "长截图操作说明")

    init(offscreen: Bool) {
        super.init(frame: .zero)
        if !offscreen, UserDefaults.standard.object(forKey: Self.legacyKey) != nil {
            UserDefaults.standard.removeObject(forKey: Self.legacyKey)
        }
        for tool in AnnotationToolbarLayout.visibleTools {
            let button = CaptureToolbarToolButton(tool: tool)
            button.onTap = { [weak self] in
                guard let self else { return }
                self.choose(currentTool == tool ? .move : tool)
            }
            if tool.supportsStyle {
                button.onRightClick = { [weak self] in self?.choose(tool); self?.onStyle?() }
            }
            toolButtons[tool] = button
            addSubview(button)
        }
        for action in CaptureToolbarAction.allCases {
            let button = CaptureToolbarButton(action: action)
            button.onTap = { [weak self] in self?.onAction?(action) }
            actionButtons[action] = button
            addSubview(button)
        }
        undo.onTap = { [weak self] in self?.onUndo?() }
        more.toolTip = "更多标注工具、导出和选区设置"
        more.onTap = { [weak self] in self?.showMenu() }
        help.onTap = { [weak self] in self?.showHelp() }
        help.toolTip = "查看长截图操作说明"
        for button in [undo, more, help] { addSubview(button) }
        setToolShortcuts(settings: nil)
        setHistoryState(canUndo: false, canRedo: false)
        setAccessibilityRole(.toolbar)
        setAccessibilityLabel("截图工具栏")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func choose(_ tool: AnnotationTool) {
        setCurrentTool(tool)
        onToolSelected?(tool)
    }

    func setCurrentTool(_ tool: AnnotationTool) {
        currentTool = tool
        for (candidate, button) in toolButtons { button.isSelected = candidate == tool }
        needsLayout = true
    }

    func setToolShortcuts(settings: AppSettings?) {
        for (tool, button) in toolButtons {
            let key = settings?.annotationToolConfiguration(tool) ?? .annotationTool(tool)
            let hint = key.isAnnotationShortcut ? "  " + key.displayString : ""
            button.toolTip = tool.title + hint + (tool.supportsStyle ? " · 右键调整样式" : "")
        }
    }

    func setHistoryState(canUndo: Bool, canRedo: Bool) {
        self.canUndo = canUndo
        self.canRedo = canRedo
        undo.isEnabled = canUndo
    }

    func setSizeControlsEnabled(_ enabled: Bool) { sizeEnabled = enabled }
    func setShadowLevel(_ level: CaptureToolbarShadowLevel) { shadowLevel = level }
    func setCrosshairOn(_ enabled: Bool) { crosshairOn = enabled }
    func resetUserOffset() { userOffset = .zero }
    func clearPointerHover() { for case let button as CaptureToolbarIconButton in subviews { button.isHovering = false } }

    private var toolsOnStrip: [AnnotationTool] {
        let tools = AnnotationToolbarLayout.visibleTools
        let order = AnnotationToolbarLayout.order
        let defaultOrder = order == AnnotationTool.allCases || order.map(\.rawValue) == AppSettings.defaultAnnotationToolOrder
        let ranked = defaultOrder ? Self.compactTools.filter(tools.contains) + tools.filter { !Self.compactTools.contains($0) } : tools
        var visible = Array(ranked.prefix(9))
        if currentTool != .move, tools.contains(currentTool), !visible.contains(currentTool), !visible.isEmpty {
            visible[visible.count - 1] = currentTool
        }
        return visible
    }

    private var strip: [CaptureToolbarIconButton] {
        if isRecordingMode { return [.record, .cancel].compactMap { actionButtons[$0] } }
        if isScrollingCapture { return [.cancel, .ocr, .save, .copyClosing].compactMap { actionButtons[$0] } }
        let actions: [CaptureToolbarAction] = [.ocr, .cancel] + (canStartScroll ? [.scroll] : []) + [.save, .copyClosing]
        return toolsOnStrip.compactMap { toolButtons[$0] } + [actionButtons[.pin], undo].compactMap { $0 } + actions.compactMap { actionButtons[$0] }
    }

    private var edgePadding: CGFloat { isScrollingCapture ? 5 : 7 }

    private func arrangement(width: CGFloat) -> (columns: Int, rows: Int, size: CGSize) {
        let count = strip.count
        let capacity = max(1, Int(min(CGFloat(count), (width - edgePadding * 2) / Self.pitch)))
        let rows = (count + capacity - 1) / capacity
        let columns = (count + rows - 1) / rows
        let size = CGSize(width: CGFloat(columns) * Self.pitch + edgePadding * 2,
                          height: CGFloat(rows - 1) * Self.pitch + Self.rowHeight)
        return (columns, rows, size)
    }

    private var helpLane: CGFloat { isScrollingCapture ? 46 : 0 }
    private var plateFrame: CGRect { CGRect(x: 0, y: 0, width: max(0, bounds.width - helpLane), height: bounds.height) }
    var preferredSize: CGSize {
        let plate = arrangement(width: Self.width).size
        return CGSize(width: plate.width + helpLane, height: plate.height)
    }
    var styleButtonFrame: CGRect? { toolButtons[currentTool].flatMap { $0.isHidden ? nil : $0.frame } ?? more.frame }

    func placement(for selection: CGRect, screenBounds: CGRect) -> CGRect {
        let margin: CGFloat = 4
        let plate = arrangement(width: max(Self.pitch + 14, screenBounds.width - 2 * margin - helpLane)).size
        let size = CGSize(width: plate.width + helpLane, height: plate.height)
        let below = selection.minY - 10 - size.height
        let above = selection.maxY + 10
        let anchorY = below >= screenBounds.minY + margin || above + size.height > screenBounds.maxY - margin ? below : above
        let x = min(max(selection.midX - plate.width / 2 + userOffset.width, screenBounds.minX + margin),
                    screenBounds.maxX - margin - size.width)
        let y = min(max(anchorY + userOffset.height, screenBounds.minY + margin), screenBounds.maxY - margin - size.height)
        return CGRect(origin: CGPoint(x: x, y: y), size: size)
    }

    override func layout() {
        super.layout()
        for view in subviews { view.isHidden = true }
        let items = strip
        let layout = arrangement(width: plateFrame.width)
        for (index, button) in items.enumerated() {
            let row = index / layout.columns
            let col = index % layout.columns
            let inRow = min(layout.columns, items.count - row * layout.columns)
            let centerX = plateFrame.midX + (CGFloat(col) - CGFloat(inRow - 1) / 2) * Self.pitch
            let centerY = bounds.maxY - Self.rowHeight / 2 - CGFloat(row) * Self.pitch
            button.frame = CGRect(x: centerX - 13, y: centerY - 13, width: 26, height: 26)
            button.isHidden = false
            if button === actionButtons[.pin] {
                // The small menu arrow shares the pin's slot. Its hit region is separate.
                button.frame.size.width = 21
                button.frame.origin.x -= 2
                more.frame = CGRect(x: button.frame.maxX, y: button.frame.minY, width: 11, height: 26)
                more.isHidden = false
            }
        }
        if isScrollingCapture {
            // Help is a separate round control to the right of the four commands.
            help.frame = CGRect(x: plateFrame.maxX + 22, y: bounds.midY - 11, width: 22, height: 22)
            help.isHidden = false
            toolTip = "右键查看长截图操作说明"
        } else { toolTip = nil }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let plate = NSBezierPath(roundedRect: plateFrame.insetBy(dx: 0.5, dy: 0.5), xRadius: Self.cornerRadius, yRadius: Self.cornerRadius)
        NSColor(srgbRed: 0.105, green: 0.11, blue: 0.12, alpha: 0.96).setFill()
        plate.fill()
        NSColor(white: 1, alpha: 0.21).setStroke()
        plate.lineWidth = 0.8
        plate.stroke()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        dragStart = event.locationInWindow
        initialOffset = userOffset
    }

    override func mouseDragged(with event: NSEvent) {
        guard let dragStart else { return }
        userOffset = CGSize(width: initialOffset.width + event.locationInWindow.x - dragStart.x,
                            height: initialOffset.height + event.locationInWindow.y - dragStart.y)
        onUserMoved?()
    }

    override func mouseUp(with event: NSEvent) { dragStart = nil }

    private enum Entry {
        case tool(AnnotationTool), action(CaptureToolbarAction), style, redo, editSize, step(Bool), shadow(CaptureToolbarShadowLevel), crosshair, reset
        var title: String {
            switch self {
            case .tool(let tool): tool.title
            case .action(.copyKeeping): "拷贝并继续编辑"
            case .action(.scroll): "从选区开始长截图"
            case .action(let action): action.label
            case .style: "标注样式…"
            case .redo: "重做"
            case .editSize: "编辑选区尺寸…"
            case .step(let shrink): shrink ? "缩小选区" : "放大选区"
            case .shadow(let level): level.title
            case .crosshair: "显示十字线"
            case .reset: "重置工具栏位置"
            }
        }
    }

    private var entries: [Entry] {
        let tools = AnnotationToolbarLayout.visibleTools.filter { !toolsOnStrip.contains($0) }.map(Entry.tool)
        return tools + (currentTool.supportsStyle ? [.style] : []) + [.redo, .action(.copyKeeping), .action(.pin), .action(.saveAs)]
            + (canStartScroll ? [.action(.scroll)] : []) + [.editSize, .step(true), .step(false), .crosshair, .reset]
    }

    private func perform(_ entry: Entry) {
        switch entry {
        case .tool(let tool): choose(tool)
        case .action(let action): onAction?(action)
        case .style: onStyle?()
        case .redo: if canRedo { onRedo?() }
        case .editSize: if sizeEnabled { onSizeChipTap?() }
        case .step(let shrink): if sizeEnabled { onStepSize?((shrink ? -1 : 1) * (NSEvent.modifierFlags.contains(.shift) ? 10 : 1)) }
        case .shadow(let level): shadowLevel = level; onShadowLevelChanged?(level)
        case .crosshair: crosshairOn.toggle(); onCrosshairToggled?(crosshairOn)
        case .reset: resetUserOffset(); onUserMoved?()
        }
    }

    private func menuItem(_ entry: Entry) -> NSMenuItem {
        let item = NSMenuItem(title: entry.title, action: #selector(runMenuItem(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = entry
        switch entry {
        case .crosshair: item.state = crosshairOn ? .on : .off
        case .shadow(let level): item.state = level == shadowLevel ? .on : .off
        case .redo: item.isEnabled = canRedo
        case .editSize, .step: item.isEnabled = sizeEnabled
        default: break
        }
        return item
    }

    private func showMenu() {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for entry in entries { menu.addItem(menuItem(entry)) }
        let shadows = NSMenu(title: "导出阴影")
        for level in CaptureToolbarShadowLevel.allCases { shadows.addItem(menuItem(.shadow(level))) }
        let item = NSMenuItem(title: "导出阴影", action: nil, keyEquivalent: "")
        item.submenu = shadows
        menu.addItem(item)
        menu.popUp(positioning: nil, at: CGPoint(x: more.frame.minX, y: more.frame.minY), in: self)
    }

    @objc private func runMenuItem(_ sender: NSMenuItem) {
        if let entry = sender.representedObject as? Entry { perform(entry) }
    }

    private func showHelp() {
        if helpPopover?.isShown == true { helpPopover?.close(); return }
        let content = NSStackView()
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 5
        content.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        for (key, command) in [("↓", "向下滚动采集"), ("空格", "拷贝长截图"), ("↩", "保存图片"), ("O", "识别文字"), ("Esc", "取消")] {
            let row = NSStackView()
            row.spacing = 8
            let keyLabel = NSTextField(labelWithString: key)
            keyLabel.font = .systemFont(ofSize: 11, weight: .semibold)
            keyLabel.widthAnchor.constraint(equalToConstant: 28).isActive = true
            let name = NSTextField(labelWithString: command)
            name.font = .systemFont(ofSize: 12)
            row.addArrangedSubview(keyLabel)
            row.addArrangedSubview(name)
            content.addArrangedSubview(row)
        }
        let controller = NSViewController()
        controller.view = content
        controller.preferredContentSize = content.fittingSize
        let popup = NSPopover()
        popup.behavior = .transient
        popup.contentViewController = controller
        popup.show(relativeTo: help.bounds, of: help, preferredEdge: .maxY)
        helpPopover = popup
    }

    override func rightMouseDown(with event: NSEvent) {
        if isScrollingCapture { showHelp() }
        else if !isRecordingMode { showMenu() }
    }

    // Stable inspection points for event routing and the pixel regression suite.
    func buttonFramesForTesting() -> [(action: CaptureToolbarAction, frame: CGRect)] {
        strip.compactMap { ($0 as? CaptureToolbarButton).map { ($0.toolbarAction, $0.frame) } }
    }
    func toolButtonFramesForTesting() -> [(tool: AnnotationTool, frame: CGRect)] {
        strip.compactMap { ($0 as? CaptureToolbarToolButton).map { ($0.tool, $0.frame) } }
    }
    func historyButtonFramesForTesting() -> [(isRedo: Bool, frame: CGRect)] { undo.isHidden ? [] : [(false, undo.frame)] }
    var visibleToolCountForTesting: Int { toolButtonFramesForTesting().count }
    var visibleHistoryCountForTesting: Int { historyButtonFramesForTesting().count }
    var canUndoForTesting: Bool { canUndo }
    var canRedoForTesting: Bool { canRedo }
    var moreButtonFrame: CGRect { more.frame }
    var userOffsetForTesting: CGSize { userOffset }
    var shadowLevelForTesting: CaptureToolbarShadowLevel { shadowLevel }
    var isCrosshairOnForTesting: Bool { crosshairOn }
    var moreMenuItemTitlesForTesting: [String] { entries.map(\.title) }
    func performMoreMenuItemForTesting(title: String) -> Bool {
        guard let entry = entries.first(where: { $0.title == title }) else { return false }
        perform(entry)
        return true
    }
    func performSizeStepForTesting(shrink: Bool, shift: Bool) { if sizeEnabled { onStepSize?((shrink ? -1 : 1) * (shift ? 10 : 1)) } }
    func performCrosshairToggleForTesting() { perform(.crosshair) }
    func performShadowSelectionForTesting(_ level: CaptureToolbarShadowLevel) { perform(.shadow(level)) }
    func applyUserOffsetForTesting(_ offset: CGSize) { userOffset = offset; onUserMoved?() }
    func setToolHoverForTesting(_ tool: AnnotationTool, hovering: Bool) { toolButtons[tool]?.isHovering = hovering }
}

@MainActor
class CaptureToolbarIconButton: NSControl {
    let symbol: String
    let label: String
    var onTap: (() -> Void)?
    var onRightClick: (() -> Void)?
    var isSelected = false {
        didSet { setAccessibilityValue(isSelected ? 1 : 0); needsDisplay = true }
    }
    var isHovering = false { didSet { needsDisplay = true } }
    private var pressed = false { didSet { needsDisplay = true } }
    override var isEnabled: Bool {
        didSet { setAccessibilityEnabled(isEnabled); needsDisplay = true }
    }

    init(symbol: String, label: String) {
        self.symbol = symbol
        self.label = label
        super.init(frame: .zero)
        toolTip = label
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(label)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func accessibilityPerformPress() -> Bool {
        guard isEnabled, !isHidden, let onTap else { return false }
        onTap()
        return true
    }
    override func hitTest(_ point: NSPoint) -> NSView? { isEnabled ? super.hitTest(point) : nil }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
    }
    override func mouseEntered(with event: NSEvent) { isHovering = true }
    override func mouseExited(with event: NSEvent) { isHovering = false }
    override func mouseDown(with event: NSEvent) { pressed = true }
    override func mouseUp(with event: NSEvent) {
        guard pressed else { return }
        pressed = false
        if bounds.contains(convert(event.locationInWindow, from: nil)) { _ = accessibilityPerformPress() }
    }
    override func rightMouseDown(with event: NSEvent) {
        if let onRightClick { onRightClick() }
        else { superview?.rightMouseDown(with: event) }
    }
    override func draw(_ dirtyRect: NSRect) {
        guard let cg = NSGraphicsContext.current?.cgContext else { return }
        if symbol == "questionmark.circle" {
            NSColor(white: 0.12, alpha: 0.96).setFill()
            NSBezierPath(ovalIn: bounds.insetBy(dx: 1, dy: 1)).fill()
        } else if symbol == "checkmark" || isSelected || isHovering || pressed {
            let blue = NSColor(srgbRed: 0.12, green: 0.48, blue: 0.98, alpha: 1)
            let fill: NSColor = symbol == "checkmark" ? blue
                : (isSelected ? blue.withAlphaComponent(0.26) : .white.withAlphaComponent(pressed ? 0.23 : 0.12))
            fill.setFill()
            let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 5.5, yRadius: 5.5)
            shape.fill()
            if isSelected {
                blue.withAlphaComponent(0.85).setStroke()
                shape.lineWidth = 0.9
                shape.stroke()
            }
        }
        let ink = NSColor(white: 1, alpha: isEnabled ? 0.95 : 0.32)
        ink.setFill()
        ink.setStroke()
        cg.saveGState()
        cg.translateBy(x: bounds.midX - 10, y: bounds.midY - 10)
        let path = NSBezierPath()
        path.lineWidth = 1.15
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        func line(_ from: CGPoint, _ to: CGPoint) { path.move(to: from); path.line(to: to) }
        func polygon(_ points: [CGPoint]) {
            guard let first = points.first else { return }
            path.move(to: first)
            for point in points.dropFirst() { path.line(to: point) }
            path.close()
        }
        func square(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) -> CGRect {
            CGRect(x: x, y: y, width: width, height: height)
        }
        switch symbol {
        case "rectangle": path.appendRect(square(4, 4, 12, 12)); path.stroke()
        case "circle": path.appendOval(in: square(3.5, 3.5, 13, 13)); path.stroke()
        case "line.diagonal": line(.init(x: 4,y: 4), .init(x: 16,y: 16)); path.stroke()
        case "arrow.up.right":
            polygon([.init(x: 2.5,y: 2.5), .init(x: 12,y: 14), .init(x: 8,y: 14),
                     .init(x: 17,y: 17), .init(x: 15,y: 9), .init(x: 13,y: 12)])
            path.fill()
        case "scribble":
            polygon([.init(x: 3.5,y: 3.5), .init(x: 7,y: 3.5), .init(x: 17,y: 13.5),
                     .init(x: 13.5,y: 17), .init(x: 3.5,y: 7)]); path.stroke()
        case "squareshape.split.2x2":
            path.appendRect(square(4, 4, 12, 12)); path.stroke()
            square(4, 4, 6, 6).fill(); square(10, 10, 6, 6).fill()
        case "text.cursor":
            path.move(to: .init(x: 4,y: 3.5)); path.line(to: .init(x: 10,y: 17)); path.line(to: .init(x: 16,y: 3.5))
            line(.init(x: 6.3,y: 8), .init(x: 13.7,y: 8)); path.stroke()
        case "note.text", "number.circle":
            path.appendOval(in: square(2.5, 2.5, 15, 15)); path.stroke()
            drawText("1", ink: ink, size: 12, weight: .bold)
        case "highlighter":
            path.appendRect(square(4,4,12,12)); path.appendRect(square(7,7,6,6)); path.stroke()
        case "OCR":
            NSBezierPath(roundedRect: square(0.5,3.5,19,13), xRadius: 2.4, yRadius: 2.4).fill()
            drawText("OCR", ink: NSColor(white: 0.12, alpha: 1), size: 7.2, weight: .heavy)
        case "xmark":
            line(.init(x: 4,y: 4), .init(x: 16,y: 16)); line(.init(x: 4,y: 16), .init(x: 16,y: 4)); path.stroke()
        case "checkmark":
            path.move(to: .init(x: 2.5,y: 10)); path.line(to: .init(x: 8.5,y: 3.5)); path.line(to: .init(x: 17.5,y: 17)); path.stroke()
        case "square.and.arrow.down":
            path.move(to: .init(x: 3,y: 7)); path.line(to: .init(x: 3,y: 4)); path.line(to: .init(x: 17,y: 4)); path.line(to: .init(x: 17,y: 7))
            line(.init(x: 10,y: 17), .init(x: 10,y: 7)); path.move(to: .init(x: 7.5,y: 9.5)); path.line(to: .init(x: 10,y: 7)); path.line(to: .init(x: 12.5,y: 9.5)); path.stroke()
        case "arrow.up.and.down.square":
            path.appendRoundedRect(square(6.5,5.5,7,9), xRadius: 1, yRadius: 1)
            path.move(to: .init(x: 7,y: 16)); path.line(to: .init(x: 10,y: 18)); path.line(to: .init(x: 13,y: 16))
            path.move(to: .init(x: 7,y: 4)); path.line(to: .init(x: 10,y: 2)); path.line(to: .init(x: 13,y: 4)); path.stroke()
        case "chevron.down":
            path.move(to: .init(x: 7,y: 11.5)); path.line(to: .init(x: 10,y: 8.5)); path.line(to: .init(x: 13,y: 11.5)); path.stroke()
        case "questionmark.circle": drawText("?", ink: ink, size: 14, weight: .semibold)
        default:
            let template = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular).applying(.init(paletteColors: [ink]))
            if let image = template?.withSymbolConfiguration(config) {
                let size = image.size
                let ratio = min(17 / max(1, size.width), 17 / max(1, size.height))
                let rect = square(10 - size.width*ratio/2, 10 - size.height*ratio/2, size.width*ratio, size.height*ratio)
                image.draw(in: rect)
            }
        }
        cg.restoreGState()
    }
    private func drawText(_ value: String, ink: NSColor, size: CGFloat, weight: NSFont.Weight) {
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: ink]
        let label = value as NSString
        let extent = label.size(withAttributes: attributes)
        label.draw(at: CGPoint(x: 10 - extent.width / 2, y: 10 - extent.height / 2), withAttributes: attributes)
    }
}

final class CaptureToolbarButton: CaptureToolbarIconButton {
    let toolbarAction: CaptureToolbarAction
    init(action: CaptureToolbarAction) {
        toolbarAction = action
        super.init(symbol: action == .ocr ? "OCR" : (action == .pin ? "pin.fill" : action.symbol), label: action.label)
        if action == .copyClosing { toolTip = "完成并拷贝  空格" }
        if action == .save { toolTip = "保存  ↩" }
        if action == .pin { toolTip = "贴图  T" }
        if action == .scroll { toolTip = "长截图  S" }
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

final class CaptureToolbarToolButton: CaptureToolbarIconButton {
    let tool: AnnotationTool
    init(tool: AnnotationTool) {
        self.tool = tool
        super.init(symbol: tool.symbol, label: tool.title)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

final class CaptureToolbarHistoryButton: CaptureToolbarIconButton {
    let isRedo: Bool
    init(isRedo: Bool) {
        self.isRedo = isRedo
        super.init(symbol: isRedo ? "arrow.uturn.forward" : "arrow.uturn.backward", label: isRedo ? "重做" : "撤销")
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
