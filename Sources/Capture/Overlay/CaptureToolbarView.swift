import AppKit
import SwiftUI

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

    /// Map custom slider sizes to the nearest toolbar preset.
    static func level(enabled: Bool, size: Double) -> CaptureToolbarShadowLevel {
        guard enabled else { return .none }
        switch size {
        case ...12: return .light
        case ...22: return .medium
        default: return .strong
        }
    }
}


/// Floating toolbar shared by the capture and scrolling editors.
/// The drawing slots and their keyboard equivalents are independent of the screen scale.
@MainActor
final class CaptureToolbarView: NSView {
    static let rowHeight: CGFloat = 40
    static let cornerRadius: CGFloat = 12
    static let buttonSize: CGFloat = 31
    static let pitch: CGFloat = 32
    private static let legacyKey = "captureToolbarAuxRowVisible"

    var onToolSelected: ((AnnotationTool) -> Void)?
    var onUndo: (() -> Void)?
    var onRedo: (() -> Void)?
    var onStyle: (() -> Void)?
    var onStyleChange: ((AnnotationStyle) -> Void)?
    var onAction: ((CaptureToolbarAction) -> Void)?
    var onStepSize: ((CGFloat) -> Void)?
    var onSizeChipTap: (() -> Void)?
    var onShadowLevelChanged: ((CaptureToolbarShadowLevel) -> Void)?
    var onCrosshairToggled: ((Bool) -> Void)?
    var onUserMoved: (() -> Void)?
    var onControlClick: (() -> Void)?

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
    private var helpPopover: NSPopover?
    private let help = CaptureToolbarIconButton(symbol: "questionmark", label: "长截图操作说明")

    private let plate: CaptureToolbarPlate
    private let offscreen: Bool
    private(set) var styleBar: AnnotationStyleBar?
    private var presentedStyle: AnnotationStyle?
    private var styledTool: AnnotationTool?

    init(offscreen: Bool, defaults: UserDefaults = .standard) {
        plate = CaptureToolbarPlate(offscreen: offscreen)
        self.offscreen = offscreen
        super.init(frame: .zero)
        appearance = AppearanceRuntime.overrideAppearance
        addSubview(plate)
        if !offscreen {
            NSWorkspace.shared.notificationCenter.addObserver(
                self, selector: #selector(displayOptionsChanged),
                name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil
            )
        }
        if !offscreen, defaults.object(forKey: Self.legacyKey) != nil {
            defaults.removeObject(forKey: Self.legacyKey)
        }
        for tool in AnnotationTool.allCases {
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
        if let pin = actionButtons[.pin] {
            pin.setAccessibilityHelp("按下可贴图，也可打开更多截图操作。")
            pin.setAccessibilityCustomActions([NSAccessibilityCustomAction(name: "更多截图操作") { [weak self, weak pin] in
                guard let self, let pin, !pin.isHidden, self.window?.isVisible == true else { return false }
                self.makeContextMenu().popUp(positioning: nil, at: CGPoint(x: pin.bounds.midX, y: pin.bounds.minY), in: pin)
                return true
            }])
        }
        help.onTap = { [weak self] in self?.showHelp() }
        help.toolTip = "查看长截图操作说明"
        for button in [undo, help] { addSubview(button) }
        setToolShortcuts(settings: nil)
        setCurrentTool(.move)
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

    func setAnnotationStyle(_ style: AnnotationStyle?) {
        guard presentedStyle != style || (style != nil && styledTool != currentTool) else { return }
        presentedStyle = style
        styledTool = style == nil ? nil : currentTool
        if let style {
            let bar: AnnotationStyleBar
            if let styleBar {
                bar = styleBar
            } else {
                bar = AnnotationStyleBar(offscreen: offscreen)
                bar.onChange = { [weak self] value in self?.onStyleChange?(value) }
                addSubview(bar)
                styleBar = bar
            }
            bar.configure(tool: currentTool, style: style)
            bar.isHidden = false
        } else {
            styleBar?.dismissColorEditor()
            styleBar?.isHidden = true
        }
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

    private var strip: [CaptureToolbarIconButton] {
        if isRecordingMode { return [.record, .cancel].compactMap { actionButtons[$0] } }
        if isScrollingCapture { return [.cancel, .ocr, .save, .copyClosing].compactMap { actionButtons[$0] } }
        let actions: [CaptureToolbarAction] = [.ocr, .cancel] + (canStartScroll ? [.scroll] : []) + [.save, .copyClosing]
        return AnnotationToolbarLayout.visibleTools.compactMap { toolButtons[$0] }
            + [actionButtons[.pin], undo].compactMap { $0 } + actions.compactMap { actionButtons[$0] }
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
    private struct ToolbarLayout {
        let plate: CGRect
        let accessory: CGRect
        let size: CGSize
    }

    private func toolbarLayout(forWidth width: CGFloat) -> ToolbarLayout {
        let availableWidth = max(Self.pitch + edgePadding * 2, width - helpLane)
        let main = arrangement(width: availableWidth).size
        // The secondary controls wrap inside the existing strip. The separate
        // scrolling-help button occupies its own lane outside both plates.
        let accessory = presentedStyle == nil ? CGSize.zero : (styleBar?.fittingSize(forWidth: main.width) ?? .zero)
        let mainY = accessory.height > 0 ? accessory.height + 5 : 0
        return ToolbarLayout(
            plate: CGRect(x: 0, y: mainY, width: main.width, height: main.height),
            accessory: CGRect(origin: .zero, size: accessory),
            size: CGSize(width: main.width + helpLane, height: mainY + main.height)
        )
    }

    var preferredSize: CGSize { toolbarLayout(forWidth: .infinity).size }

    func placement(for selection: CGRect, screenBounds: CGRect) -> CGRect {
        let margin: CGFloat = 4
        let layout = toolbarLayout(forWidth: screenBounds.width - 2 * margin)
        let size = layout.size
        let below = selection.minY - 10 - size.height
        let above = selection.maxY + 10
        let anchorY = below >= screenBounds.minY + margin || above + size.height > screenBounds.maxY - margin ? below : above
        let x = min(max(selection.midX - layout.plate.midX + userOffset.width, screenBounds.minX + margin),
                    screenBounds.maxX - margin - size.width)
        let y = min(max(anchorY + userOffset.height, screenBounds.minY + margin), screenBounds.maxY - margin - size.height)
        return CGRect(origin: CGPoint(x: x, y: y), size: size)
    }

    override func layout() {
        super.layout()
        let geometry = toolbarLayout(forWidth: bounds.width)
        let plateFrame = geometry.plate
        plate.frame = plateFrame
        styleBar?.frame = geometry.accessory
        for case let button as CaptureToolbarIconButton in subviews { button.isHidden = true }
        let items = strip
        let layout = arrangement(width: plateFrame.width)
        for (index, button) in items.enumerated() {
            let row = index / layout.columns
            let col = index % layout.columns
            let inRow = min(layout.columns, items.count - row * layout.columns)
            let centerX = plateFrame.midX + (CGFloat(col) - CGFloat(inRow - 1) / 2) * Self.pitch
            let centerY = plateFrame.maxY - Self.rowHeight / 2 - CGFloat(row) * Self.pitch
            let side = Self.buttonSize
            button.frame = CGRect(x: centerX - side / 2, y: centerY - side / 2, width: side, height: side)
            button.isHidden = false
        }
        if isScrollingCapture {
            // Help is a separate round control to the right of the four commands.
            help.frame = CGRect(x: plateFrame.maxX + 22, y: plateFrame.midY - 11, width: 22, height: 22)
            help.isHidden = false
            toolTip = "右键查看长截图操作说明"
        } else { toolTip = isRecordingMode ? nil : "右键打开更多截图操作" }
        // A wrapped row starts cleanly, without an orphaned group divider.
        plate.rim.dividers = items.indices.dropFirst().compactMap { index in
            let button = items[index]
            guard !isScrollingCapture, items[index - 1].frame.midY == button.frame.midY,
                  button === actionButtons[.pin] || button === actionButtons[.ocr] else { return nil }
            let x = (items[index - 1].frame.maxX + button.frame.minX) / 2
            return plate.convert(CGRect(x: x - 0.5, y: button.frame.midY - 7, width: 1, height: 14), from: self)
        }
    }

    /// Leave the canvas below the separate help button clickable. The narrow gap
    /// between plates belongs to the toolbar so the pointer can cross it continuously.
    func containsControl(at point: CGPoint, padding: CGFloat = 0) -> Bool {
        guard let styleBar, !styleBar.isHidden else {
            return bounds.insetBy(dx: -padding, dy: -padding).contains(point)
        }
        if [plate, styleBar, help].contains(where: {
            !$0.isHidden && $0.frame.insetBy(dx: -padding, dy: -padding).contains(point)
        }) { return true }
        let minX = max(plate.frame.minX, styleBar.frame.minX)
        let maxX = min(plate.frame.maxX, styleBar.frame.maxX)
        return point.x >= minX && point.x <= maxX
            && point.y >= styleBar.frame.maxY && point.y <= plate.frame.minY
    }

    var chromeFrames: [CGRect] {
        guard let styleBar, !styleBar.isHidden else { return [bounds] }
        return [plate, styleBar, help].filter { !$0.isHidden }.map(\.frame)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return containsControl(at: local) ? super.hitTest(point) : nil
    }

    @objc private func displayOptionsChanged() {
        for case let button as CaptureToolbarIconButton in subviews { button.needsDisplay = true }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            rightMouseDown(with: event)
            return
        }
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
        let tools = AnnotationToolbarLayout.visibleTools.map(Entry.tool)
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
        case .tool(let tool): item.state = currentTool == tool ? .on : .off
        case .crosshair: item.state = crosshairOn ? .on : .off
        case .shadow(let level): item.state = level == shadowLevel ? .on : .off
        case .redo: item.isEnabled = canRedo
        case .editSize, .step: item.isEnabled = sizeEnabled
        default: break
        }
        return item
    }

    private func makeContextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.appearance = AppearanceRuntime.overrideAppearance
        menu.autoenablesItems = false
        let tools = NSMenu(title: "标注工具")
        tools.appearance = AppearanceRuntime.overrideAppearance
        for entry in entries {
            if case .tool = entry { tools.addItem(menuItem(entry)) }
            else { menu.addItem(menuItem(entry)) }
        }
        if tools.numberOfItems > 0 {
            let group = NSMenuItem(title: tools.title, action: nil, keyEquivalent: "")
            group.submenu = tools
            menu.insertItem(group, at: 0)
            menu.insertItem(.separator(), at: 1)
        }
        let shadows = NSMenu(title: "导出阴影")
        shadows.appearance = AppearanceRuntime.overrideAppearance
        for level in CaptureToolbarShadowLevel.allCases { shadows.addItem(menuItem(.shadow(level))) }
        let item = NSMenuItem(title: "导出阴影", action: nil, keyEquivalent: "")
        item.submenu = shadows
        menu.addItem(item)
        return menu
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        if event.modifierFlags.contains(.control) { onControlClick?() }
        return isScrollingCapture || isRecordingMode ? nil : makeContextMenu()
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
        popup.appearance = AppearanceRuntime.overrideAppearance
        popup.behavior = .transient
        popup.contentViewController = controller
        popup.show(relativeTo: help.bounds, of: help, preferredEdge: .maxY)
        helpPopover = popup
    }

    override func rightMouseDown(with event: NSEvent) {
        if let menu = menu(for: event) {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
        } else if isScrollingCapture { showHelp() }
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

/// The decorative views never take a click away from a button or a drag on the plate.
@MainActor
final class CaptureToolbarPlate: NSView {
    let rim: CaptureToolbarRim
    private let material: GlassSurfaceContainer?

    init(offscreen: Bool) {
        rim = CaptureToolbarRim(frame: .zero)
        material = offscreen ? nil : GlassSurfaceContainer(frame: .zero)
        super.init(frame: .zero)
        if let material { addSubview(material) }
        addSubview(rim)
        for view in subviews { view.autoresizingMask = [.width, .height] }
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        configureMaterial()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        configureMaterial()
    }

    private func configureMaterial() {
        guard let material else { return }
        material.isHidden = window == nil
        rim.drawsFallback = material.isHidden
        guard !material.isHidden else { return }
        material.configure(
            cornerRadius: CaptureToolbarView.cornerRadius, style: .regular,
            interactive: false, tint: nil,
            usesImageMaterial: true, blending: .withinWindow
        )
    }
}

@MainActor
final class CaptureToolbarRim: NSView {
    var dividers: [CGRect] = [] { didSet { if oldValue != dividers { needsDisplay = true } } }
    var drawsFallback = true { didSet { if oldValue != drawsFallback { needsDisplay = true } } }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(cgPath: RoundedRectangle(cornerRadius: CaptureToolbarView.cornerRadius, style: .continuous)
            .path(in: bounds.insetBy(dx: 0.5, dy: 0.5)).cgPath)
        if drawsFallback {
            NSColor.windowBackgroundColor.withAlphaComponent(0.90).setFill()
            path.fill()
        }
        let edge = NSColor.labelColor.withAlphaComponent(0.18)
        edge.setStroke()
        path.lineWidth = 1
        path.stroke()
        edge.setFill()
        for divider in dividers { divider.fill() }
    }
}

@MainActor
class CaptureToolbarIconButton: NSControl {
    private static let highlightRadius: CGFloat = 10
    private var highlightRect: CGRect { bounds.insetBy(dx: 0.5, dy: 0.5) }
    let symbol: String
    let label: String
    var onTap: (() -> Void)?
    var onRightClick: (() -> Void)?
    var isSelected = false {
        didSet { setAccessibilityValue(isSelected ? 1 : 0); needsDisplay = true }
    }
    var showsToolSelection: Bool { false }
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
    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) { rightMouseDown(with: event) }
        else { pressed = true }
    }
    override func mouseUp(with event: NSEvent) {
        guard pressed else { return }
        pressed = false
        if bounds.contains(convert(event.locationInWindow, from: nil)) { _ = accessibilityPerformPress() }
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        onRightClick == nil ? superview?.menu(for: event) : nil
    }
    override func rightMouseDown(with event: NSEvent) {
        if let onRightClick {
            if event.modifierFlags.contains(.control) { (superview as? CaptureToolbarView)?.onControlClick?() }
            onRightClick()
        } else { superview?.rightMouseDown(with: event) }
    }
    override func draw(_ dirtyRect: NSRect) {
        let highlighted = isEnabled && (isHovering || pressed)
        let isHelp = symbol == "questionmark"
        let drawsHighlight = highlighted || showsToolSelection
        let shape = isHelp
            ? NSBezierPath(ovalIn: bounds.insetBy(dx: 1, dy: 1))
            : NSBezierPath(cgPath: RoundedRectangle(cornerRadius: Self.highlightRadius, style: .continuous)
                .path(in: highlightRect).cgPath)
        let labelColor = NSColor.labelColor
        if isHelp {
            NSColor.windowBackgroundColor.withAlphaComponent(0.90).setFill()
            shape.fill()
        }
        if drawsHighlight || isHelp {
            let workspace = NSWorkspace.shared
            if drawsHighlight {
                let opacity = pressed ? ToolbarInk.hoverFill * 1.25
                    : highlighted ? ToolbarInk.hoverFill : ToolbarInk.capsuleRestingFill
                let fill = workspace.accessibilityDisplayShouldReduceTransparency
                    ? NSColor.windowBackgroundColor.blended(withFraction: opacity, of: labelColor) ?? .windowBackgroundColor
                    : labelColor.withAlphaComponent(opacity)
                fill.setFill()
                shape.fill()
            }
            let stroke = highlighted ? ToolbarInk.hoverStroke
                : isHelp ? ToolbarInk.capsuleActiveStroke : ToolbarInk.capsuleRestingStroke
            let contrast = workspace.accessibilityDisplayShouldIncreaseContrast
            labelColor.withAlphaComponent(contrast ? max(0.4, stroke) : stroke).setStroke()
            shape.lineWidth = contrast ? 1.5 : 1
            shape.stroke()
        }

        let alpha: CGFloat = isEnabled ? (highlighted ? 1 : 0.85) : 0.32
        CaptureToolbarGlyph(symbol: symbol, emphasized: showsToolSelection)
            .draw(at: CGPoint(x: bounds.midX, y: bounds.midY), color: labelColor, opacity: alpha)
    }
}

@MainActor
private struct CaptureToolbarGlyph: Hashable {
    let symbol: String
    let emphasized: Bool
    private struct Artwork {
        let mask: CGImage
        let frame: CGRect
    }

    private static var cache: [Self: Artwork] = [:]

    func draw(at center: CGPoint, color: NSColor, opacity: CGFloat) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let artwork: Artwork
        if let cached = Self.cache[self] {
            artwork = cached
        } else {
            let configuration = NSImage.SymbolConfiguration(pointSize: 13, weight: emphasized ? .semibold : .medium)
                .applying(.init(paletteColors: [.white]))
            guard let image = CaptureToolbarSymbols.image(for: symbol)
                    ?? NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(configuration),
                  let measured = makeArtwork(from: image) else { return }
            artwork = measured
            Self.cache[self] = measured
        }

        let frame = artwork.frame.offsetBy(dx: center.x, dy: center.y)
        context.saveGState()
        context.interpolationQuality = .high
        context.clip(to: frame, mask: artwork.mask)
        color.withAlphaComponent(opacity).setFill()
        frame.fill()
        context.restoreGState()
    }

    /// A symbol's font box includes transparent bearings. Measure its actual ink once,
    /// then use that same high-resolution mask to draw at both standard and Retina scales.
    private func makeArtwork(from icon: NSImage) -> Artwork? {
        let sampleScale: CGFloat = 6
        let width = Int(ceil(icon.size.width * sampleScale))
        let height = Int(ceil(icon.size.height * sampleScale))
        guard width > 0, height > 0,
              let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                     bytesPerRow: 4 * width, space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue),
              let pixels = bitmap.data?.assumingMemoryBound(to: UInt8.self),
              let matte = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                    bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                    bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let alpha = matte.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        bitmap.clear(CGRect(x: 0, y: 0, width: width, height: height))
        bitmap.scaleBy(x: sampleScale, y: sampleScale)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: bitmap, flipped: false)
        icon.draw(in: CGRect(origin: .zero, size: icon.size), from: .zero, operation: .sourceOver, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()

        var left = width, right = 0, top = height, bottom = 0
        var coverage = 0, weightedRow = 0
        for row in 0..<height {
            for x in 0..<width {
                let index = row * width + x
                alpha[index] = pixels[index * 4 + 3]
                let value = Int(alpha[index])
                guard value >= 16 else { continue }
                left = min(left, x)
                right = max(right, x + 1)
                top = min(top, row)
                bottom = max(bottom, row + 1)
                coverage += value
                weightedRow += row * value
            }
        }
        guard coverage > 0, let mask = matte.makeImage() else { return nil }
        let ink = CGRect(x: left, y: height - bottom, width: right - left, height: bottom - top)
        let pointsPerPixel = min(14 / ink.height, 24 / ink.width)
        let massY = CGFloat(height) - CGFloat(weightedRow) / CGFloat(coverage) - 0.5
        // A tray carries most of its ink at the bottom. Temper the correction so
        // even markedly asymmetric symbols still share the row's top and bottom edges.
        let opticalOffset = max(-0.85, min(0.85, (massY - ink.midY) * pointsPerPixel * 0.7))
        let frame = CGRect(x: -ink.midX * pointsPerPixel, y: -ink.midY * pointsPerPixel - opticalOffset,
                           width: CGFloat(width) * pointsPerPixel, height: CGFloat(height) * pointsPerPixel)
        return Artwork(mask: mask, frame: frame)
    }
}

final class CaptureToolbarButton: CaptureToolbarIconButton {
    let toolbarAction: CaptureToolbarAction
    init(action: CaptureToolbarAction) {
        toolbarAction = action
        super.init(symbol: action.symbol, label: action.label)
        if action == .copyClosing { toolTip = "完成并拷贝  空格" }
        if action == .save { toolTip = "保存  ↩" }
        if action == .pin { toolTip = "贴图  T · 右键打开更多截图操作" }
        if action == .scroll { toolTip = "长截图  S" }
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

final class CaptureToolbarToolButton: CaptureToolbarIconButton {
    let tool: AnnotationTool
    // Move is the neutral editing mode. Only an active drawing tool latches its highlight.
    override var showsToolSelection: Bool { isSelected && tool != .move }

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
