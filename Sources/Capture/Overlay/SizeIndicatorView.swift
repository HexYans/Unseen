import AppKit

/// Width, height and corner radius occupy a single 20 pt ruler at the upper-left edge.
final class SizeIndicatorView: NSView, NSTextFieldDelegate {
    static let height: CGFloat = 20
    private static let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
    private static let percentageFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
    private static let percentageFormat: FloatingPointFormatStyle<Double>.Percent = .percent.precision(.fractionLength(0))
    private static let percentageWidth = ceil((1.0.formatted(percentageFormat) as NSString)
        .size(withAttributes: [.font: percentageFont]).width)
    private static let sliderWidth: CGFloat = 94
    private static let radiusControlsWidth = sliderWidth + 4 + percentageWidth
    private static let padding: CGFloat = 7

    var text = "" { didSet { if text != oldValue { needsDisplay = true; needsLayout = true } } }
    private(set) var isEditing = false
    private(set) var activeField = 0
    var onFieldAction: (() -> Void)?
    var onPreferredSizeChange: (() -> Void)?
    var onCornerRadiusChanged: ((CGFloat) -> Void)? { didSet { needsLayout = true } }
    var cornerRadiusValue: CGFloat = 0 {
        didSet {
            slider.doubleValue = Double(cornerRadiusValue)
            slider.setAccessibilityValueDescription(radiusPercentage)
            needsDisplay = true
        }
    }
    private var radiusPercentage: String {
        (Double(cornerRadiusValue) / AppSettings.maxExportCornerRadius).formatted(Self.percentageFormat)
    }
    private lazy var slider: NSSlider = {
        let slider = NSSlider()
        slider.cell = RadiusSliderCell()
        slider.minValue = 0
        slider.maxValue = AppSettings.maxExportCornerRadius
        slider.doubleValue = Double(cornerRadiusValue)
        slider.isContinuous = true
        slider.controlSize = .small
        slider.focusRingType = .none
        slider.target = self
        slider.action = #selector(radiusChanged(_:))
        slider.toolTip = "截图圆角"
        slider.setAccessibilityLabel("截图圆角")
        slider.setAccessibilityValueDescription(radiusPercentage)
        return slider
    }()
    private var fields: [NSTextField] = []
    private let times = NSTextField(labelWithString: "×")
    override init(frame: CGRect) {
        super.init(frame: frame)
        times.textColor = SelectionBorderStyle.plateInk
        times.font = Self.font
        times.alignment = .center
        times.isHidden = true
        addSubview(times)
        addSubview(slider)
        toolTip = "点按尺寸可修改宽高"
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    var preferredSize: CGSize {
        let label = (text as NSString).size(withAttributes: [.font: Self.font]).width
        let width = isEditing ? 116 : max(82, ceil(label))
        return CGSize(width: 2 * Self.padding + width + Self.radiusControlsWidth, height: isEditing ? 24 : Self.height)
    }
    private static func dimensionText(_ value: CGFloat) -> String {
        Double(value).formatted(.number.grouping(.never).precision(.fractionLength(0...2)))
    }
    static func text(for size: CGSize) -> String {
        "\(dimensionText(size.width)) × \(dimensionText(size.height))"
    }
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        if hit === slider { return onCornerRadiusChanged == nil ? nil : slider }
        return isEditing && hit !== self ? hit : nil
    }
    override func layout() {
        super.layout()
        let end = max(0, bounds.width - Self.radiusControlsWidth - Self.padding)
        slider.frame = CGRect(x: end + 3, y: (bounds.height - 18) / 2, width: Self.sliderWidth - 3, height: 18)
        guard fields.count == 2 else { return }
        let width = (end - Self.padding - 13) / 2
        fields[0].frame = CGRect(x: Self.padding, y: 2, width: width, height: bounds.height - 4)
        times.frame = CGRect(x: fields[0].frame.maxX, y: 2, width: 13, height: bounds.height - 4)
        fields[1].frame = CGRect(x: times.frame.maxX, y: 2, width: width, height: bounds.height - 4)
    }
    override func draw(_ dirtyRect: NSRect) {
        SelectionBorderStyle.plateColor.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 3.5, yRadius: 3.5).fill()
        let percentage = radiusPercentage as NSString
        let percentageAttributes: [NSAttributedString.Key: Any] = [
            .font: Self.percentageFont, .foregroundColor: SelectionBorderStyle.plateInk.withAlphaComponent(0.86)
        ]
        let percentageSize = percentage.size(withAttributes: percentageAttributes)
        percentage.draw(at: CGPoint(x: bounds.maxX - Self.padding - percentageSize.width,
                                    y: (bounds.height - percentageSize.height) / 2), withAttributes: percentageAttributes)
        guard !isEditing else { return }
        let value = text as NSString
        let attrs: [NSAttributedString.Key: Any] = [.font: Self.font, .foregroundColor: SelectionBorderStyle.plateInk]
        let size = value.size(withAttributes: attrs)
        let labelWidth = bounds.width - Self.radiusControlsWidth - 2 * Self.padding
        value.draw(at: CGPoint(x: Self.padding + (labelWidth - size.width) / 2, y: (bounds.height - size.height) / 2), withAttributes: attrs)
    }
    @objc private func radiusChanged(_ sender: NSSlider) {
        cornerRadiusValue = CGFloat(sender.doubleValue)
        onCornerRadiusChanged?(cornerRadiusValue)
    }
    func placement(for selection: CGRect, screenBounds: CGRect, avoiding toolbarFrame: CGRect) -> CGRect {
        let size = preferredSize
        let upper = selection.maxY + 5
        let inset: CGFloat = 4
        let maxX = max(screenBounds.minX, screenBounds.maxX - size.width - inset)
        let x = min(max(selection.minX, screenBounds.minX + inset), maxX)
        let belowTop = selection.maxY - size.height - inset
        let candidates = [upper, belowTop, selection.minY - size.height - 5]
        for y in candidates {
            let rect = CGRect(origin: CGPoint(x: x, y: y), size: size)
            if screenBounds.contains(rect), toolbarFrame.isEmpty || !rect.intersects(toolbarFrame) { return rect }
        }
        let y = min(max(upper, screenBounds.minY + inset), screenBounds.maxY - size.height - inset)
        return CGRect(origin: CGPoint(x: x, y: y), size: size)
    }
    func beginEditing(width: CGFloat, height: CGFloat) {
        guard !isEditing else { return }
        isEditing = true
        activeField = 0
        fields = [width, height].enumerated().map { index, value in
            let field = NSTextField(string: Self.dimensionText(value))
            field.font = Self.font
            field.alignment = .center
            field.textColor = SelectionBorderStyle.plateInk
            field.isBordered = false
            field.drawsBackground = true
            field.focusRingType = .none
            field.usesSingleLineMode = true
            field.cell?.wraps = false
            field.cell?.isScrollable = true
            field.cell?.sendsActionOnEndEditing = false
            field.delegate = self
            field.target = self
            field.action = #selector(fieldAction)
            field.setAccessibilityLabel(index == 0 ? "选区宽度" : "选区高度")
            addSubview(field)
            return field
        }
        updateFocus()
        times.isHidden = false
        needsDisplay = true
        needsLayout = true
        onPreferredSizeChange?()
    }
    func endEditing() {
        guard isEditing else { return }
        isEditing = false
        for field in fields { field.delegate = nil; field.removeFromSuperview() }
        fields.removeAll()
        times.isHidden = true
        needsDisplay = true
        needsLayout = true
        onPreferredSizeChange?()
    }
    func focusField(_ index: Int) {
        guard fields.indices.contains(index) else { return }
        activeField = index
        updateFocus()
        window?.makeFirstResponder(fields[index])
        fields[index].selectText(nil)
    }
    func controlTextDidBeginEditing(_ notification: Notification) {
        guard let target = notification.object as? NSTextField,
              let index = fields.firstIndex(of: target) else { return }
        activeField = index
        updateFocus()
    }
    private func updateFocus() {
        let light = LightAppearance.usesLight(effectiveAppearance)
        for (index, field) in fields.enumerated() {
            let active = index == activeField
            field.backgroundColor = NSColor.black.withAlphaComponent(light ? (active ? 0.12 : 0.05) : (active ? 0.32 : 0.14))
        }
    }
    @objc private func fieldAction() { onFieldAction?() }
    var editingTextValues: (width: String, height: String) {
        guard fields.count == 2 else { return ("", "") }
        return (fields[0].stringValue, fields[1].stringValue)
    }
    func editingValues() -> (width: CGFloat?, height: CGFloat?) {
        func number(_ string: String) -> CGFloat? {
            let raw = string.trimmingCharacters(in: .whitespacesAndNewlines)
            let scanner = Scanner(string: raw)
            scanner.locale = Locale.current
            let localized = scanner.scanDouble()
            guard let value = scanner.isAtEnd ? localized : Double(raw), value.isFinite else { return nil }
            return CGFloat(value)
        }
        let values = editingTextValues
        return (number(values.width), number(values.height))
    }
    func setEditingValuesForTesting(width: String, height: String) {
        guard fields.count == 2 else { return }
        fields[0].stringValue = width
        fields[1].stringValue = height
    }
}

private final class RadiusSliderCell: NSSliderCell {
    override func drawBar(inside rect: NSRect, flipped: Bool) {
        let bar = CGRect(x: rect.minX + 2, y: rect.midY - 1.5, width: rect.width - 4, height: 3)
        SelectionBorderStyle.plateInk.withAlphaComponent(0.24).setFill()
        NSBezierPath(roundedRect: bar, xRadius: 1.5, yRadius: 1.5).fill()
    }
    override func drawKnob(_ knobRect: NSRect) {
        let center = CGPoint(x: knobRect.midX, y: knobRect.midY)
        SelectionBorderStyle.plateInk.setFill()
        NSBezierPath(ovalIn: CGRect(x: center.x - 6.5, y: center.y - 6.5, width: 13, height: 13)).fill()
    }
}
