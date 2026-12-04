import AppKit
import SwiftUI

@MainActor
final class AnnotationStyleBar: NSView {
    var onChange: ((AnnotationStyle) -> Void)?

    private let plate: CaptureToolbarPlate
    private let offscreen: Bool
    private let sizeControl = StyleAdjustment()
    private let opacityControl = StyleAdjustment()
    private let fillButton = StyleFillButton()
    private let customWell = StyleColorWell(swatch: nil)
    private let wells: [StyleColorWell]
    private var colorPopover: NSPopover?
    private var tool = AnnotationTool.move
    private var style = AnnotationStyle.defaultStyle(for: .move)

    init(offscreen: Bool) {
        self.offscreen = offscreen
        plate = CaptureToolbarPlate(offscreen: offscreen)
        wells = AnnotationPalette.overlaySwatches.map { StyleColorWell(swatch: $0) }
        super.init(frame: .zero)
        setAccessibilityRole(.toolbar)
        setAccessibilityLabel("标注样式")
        let options = NSMenu()
        options.appearance = AppearanceRuntime.overrideAppearance
        let reset = options.addItem(withTitle: "恢复当前工具的默认样式", action: #selector(resetStyle), keyEquivalent: "")
        reset.target = self
        menu = options
        addSubview(plate)
        for control in [sizeControl, opacityControl, fillButton] as [NSView] { addSubview(control) }
        for well in wells + [customWell] {
            addSubview(well)
            well.target = self
            well.action = #selector(chooseColor(_:))
        }

        fillButton.setButtonType(.toggle)
        fillButton.isBordered = false
        fillButton.title = "填充"
        fillButton.font = .systemFont(ofSize: 11, weight: .medium)
        fillButton.setAccessibilityRole(.checkBox)
        fillButton.setAccessibilityLabel("填充")
        fillButton.setAccessibilityIdentifier("annotation-style-fill")
        fillButton.toolTip = "填充图形"
        fillButton.target = self
        fillButton.action = #selector(toggleFill)
        sizeControl.slider.target = self
        sizeControl.slider.action = #selector(changeSize)
        opacityControl.slider.target = self
        opacityControl.slider.action = #selector(changeOpacity)
        configure(tool: .move, style: style)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(tool: AnnotationTool, style: AnnotationStyle) {
        if tool != self.tool { dismissColorEditor() }
        self.tool = tool
        self.style = style
        let sizeName: String
        let sizeIdentifier: String
        let sizeValue: CGFloat
        let sizeRange: ClosedRange<CGFloat>
        if tool.supportsFontSize {
            sizeName = tool == .text || tool == .note ? "字号" : "大小"
            sizeIdentifier = "annotation-style-font-size"
            sizeValue = style.fontSize
            sizeRange = AnnotationStyle.fontSizeRange
        } else if tool == .mosaic {
            sizeName = "颗粒"
            sizeIdentifier = "annotation-style-width"
            sizeValue = style.lineWidth
            sizeRange = AnnotationStyle.lineWidthRange
        } else {
            sizeName = "粗细"
            sizeIdentifier = "annotation-style-width"
            sizeValue = style.strokePercent(for: tool)
            sizeRange = AnnotationStyle.strokePercentRange
        }
        let sizeReading = tool.supportsFontSize || tool == .mosaic
            ? Double(sizeValue).formatted(.number.precision(.fractionLength(0...1)))
            : "\(Int(sizeValue.rounded()))%"
        sizeControl.configure(title: sizeName, identifier: sizeIdentifier, value: sizeValue,
                              range: sizeRange, display: sizeReading)
        opacityControl.configure(title: "透明度", identifier: "annotation-style-opacity", value: style.opacity,
                                 range: AnnotationStyle.opacityRange, display: "\(Int((style.opacity * 100).rounded()))%")
        sizeControl.isHidden = !(tool.supportsLineWidth || tool.supportsFontSize)
        opacityControl.isHidden = !tool.supportsOpacity
        fillButton.isHidden = !tool.supportsFill
        fillButton.state = style.isFilled ? .on : .off
        let hex = AnnotationDefaults.hexString(of: style.nsColor)
        for well in wells {
            well.isHidden = !tool.supportsColor
            well.state = well.swatch?.hex == hex ? .on : .off
            well.needsDisplay = true
        }
        customWell.isHidden = !tool.supportsColor
        customWell.toolTip = "自定义颜色 · #" + hex
        needsLayout = true
    }

    private func commit(_ updated: AnnotationStyle) {
        let updated = updated.clamped(for: tool)
        guard updated != style else { return }
        onChange?(updated)
        if style != updated { configure(tool: tool, style: updated) }
    }

    @objc private func changeSize() {
        var updated = style
        let value = CGFloat(sizeControl.slider.doubleValue.rounded())
        if tool.supportsFontSize {
            updated.fontSize = value
        } else if tool == .mosaic {
            updated.lineWidth = value
        } else {
            updated.setStrokePercent(value, for: tool)
        }
        commit(updated)
    }

    @objc private func changeOpacity() {
        var updated = style
        updated.opacity = CGFloat((opacityControl.slider.doubleValue * 100).rounded() / 100)
        commit(updated)
    }

    @objc private func toggleFill() {
        var updated = style
        updated.isFilled = fillButton.state == .on
        commit(updated)
    }

    @objc private func resetStyle() {
        dismissColorEditor()
        commit(.defaultStyle(for: tool))
    }

    func applyCustomColor(_ color: NSColor) {
        guard tool.supportsColor, let srgb = color.usingColorSpace(.sRGB) else { return }
        var updated = style
        updated.color = srgb.withAlphaComponent(1)
        commit(updated)
    }

    @objc private func chooseColor(_ sender: StyleColorWell) {
        if let swatch = sender.swatch {
            dismissColorEditor()
            applyCustomColor(swatch.color)
            return
        }
        guard !offscreen, window?.isVisible == true else { return }
        if colorPopover?.isShown == true { dismissColorEditor(); return }
        let popover = NSPopover()
        popover.appearance = AppearanceRuntime.overrideAppearance
        popover.behavior = .transient
        let editor = StyleColorEditor(color: style.nsColor) { [weak self] color in self?.applyCustomColor(color) }
        popover.contentViewController = NSHostingController(rootView: editor)
        popover.contentSize = CGSize(width: 226, height: 132)
        colorPopover = popover
        popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
    }

    func focusFirstControl() {
        window?.makeFirstResponder(sizeControl.isHidden ? opacityControl.slider : sizeControl.slider)
    }

    func dismissColorEditor() {
        colorPopover?.close()
        colorPopover = nil
    }

    override func viewDidHide() {
        super.viewDidHide()
        dismissColorEditor()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== window { dismissColorEditor() }
        super.viewWillMove(toWindow: newWindow)
    }

    // The padding between controls belongs to the bar, including when it overlaps the selection.
    override func mouseDown(with event: NSEvent) {}
    override func mouseDragged(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {}
    override func scrollWheel(with event: NSEvent) {}

    private struct Item {
        let view: NSView
        let minWidth: CGFloat
        let idealWidth: CGFloat
        let gap: CGFloat
    }

    private static let rowHeight: CGFloat = 34

    private func contentWidth(_ width: CGFloat) -> CGFloat {
        // A four-button scroll toolbar leaves room for two rows of six swatches.
        let inset: CGFloat = width < 160 ? 7 : 12
        return max(1, width - 2 * inset)
    }

    private func rows(forWidth width: CGFloat) -> [[Item]] {
        let adjustments = [
            Item(view: sizeControl, minWidth: 78, idealWidth: 132, gap: 14),
            Item(view: opacityControl, minWidth: 78, idealWidth: 132, gap: 14),
            Item(view: fillButton, minWidth: 48, idealWidth: 48, gap: 12)
        ].filter { !$0.view.isHidden }
        var palette = [Item]()
        if tool.supportsColor {
            for well in wells {
                palette.append(Item(view: well, minWidth: 19, idealWidth: 23, gap: palette.isEmpty ? 14 : 0))
            }
            palette.append(Item(view: customWell, minWidth: 24, idealWidth: 24, gap: 4))
        }

        let available = contentWidth(width)
        let all = adjustments + palette
        if Self.rowWidth(all, at: \.minWidth) <= available { return all.isEmpty ? [] : [all] }

        // Give the palette a fresh row on a narrow display, keeping its colours together.
        var rows: [[Item]] = []
        for group in [adjustments, palette] {
            var row: [Item] = []
            var used: CGFloat = 0
            for item in group {
                if !row.isEmpty, used + item.gap + item.minWidth > available {
                    rows.append(row)
                    row = []
                    used = 0
                }
                used += (row.isEmpty ? 0 : item.gap) + item.minWidth
                row.append(item)
            }
            if !row.isEmpty { rows.append(row) }
        }
        return rows
    }

    private static func rowWidth(_ row: [Item], at key: KeyPath<Item, CGFloat>) -> CGFloat {
        row.reduce(CGFloat.zero) { $0 + $1[keyPath: key] + $1.gap } - (row.first?.gap ?? 0)
    }

    func fittingSize(forWidth width: CGFloat) -> CGSize {
        let count = rows(forWidth: width).count
        let height = count == 1 ? CaptureToolbarView.rowHeight : CGFloat(count) * Self.rowHeight + 8
        return CGSize(width: width, height: height)
    }

    override func layout() {
        super.layout()
        plate.frame = bounds
        let available = contentWidth(bounds.width)
        var dividers: [CGRect] = []
        let rows = rows(forWidth: bounds.width)
        let top = bounds.midY + CGFloat(rows.count) * Self.rowHeight / 2
        for (index, row) in rows.enumerated() {
            let minimum = Self.rowWidth(row, at: \.minWidth)
            let ideal = Self.rowWidth(row, at: \.idealWidth)
            let growth = max(0, min(1, (available - minimum) / max(1, ideal - minimum)))
            var x = (bounds.width - min(available, ideal)) / 2
            let y = top - CGFloat(index + 1) * Self.rowHeight
            for (column, item) in row.enumerated() {
                if column > 0 {
                    if item.view === wells.first {
                        dividers.append(CGRect(x: floor(x + item.gap / 2), y: y + 8, width: 1, height: 18))
                    }
                    x += item.gap
                }
                let width = min(available, item.minWidth + growth * (item.idealWidth - item.minWidth))
                let origin = x.rounded()
                x += width
                item.view.frame = CGRect(x: origin, y: y, width: x.rounded() - origin, height: Self.rowHeight)
            }
        }
        plate.rim.dividers = dividers
    }
}

@MainActor
private final class StyleAdjustment: NSView {
    let slider = NSSlider()
    private let sliderCell = StyleSliderCell()
    private let caption = StyleSliderLabel(labelWithString: "")
    private let reading = StyleSliderLabel(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        caption.font = .systemFont(ofSize: 11, weight: .medium)
        reading.font = .monospacedDigitSystemFont(ofSize: 10, weight: .medium)
        reading.textColor = .secondaryLabelColor
        reading.alignment = .right
        for label in [caption, reading] {
            label.setAccessibilityElement(false)
            addSubview(label)
        }
        slider.cell = sliderCell
        slider.isContinuous = true
        slider.controlSize = .small
        addSubview(slider)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(title: String, identifier: String, value: CGFloat, range: ClosedRange<CGFloat>, display: String) {
        caption.stringValue = title
        reading.stringValue = display
        slider.minValue = Double(range.lowerBound)
        slider.maxValue = Double(range.upperBound)
        slider.doubleValue = Double(value)
        slider.toolTip = title + " · " + display
        slider.setAccessibilityLabel(title)
        slider.setAccessibilityIdentifier(identifier)
        slider.setAccessibilityValueDescription(display)
    }

    override func layout() {
        super.layout()
        let valueWidth: CGFloat = min(32, bounds.width / 2)
        let labelHeight: CGFloat = 16
        let labelY = bounds.midY
        slider.frame = CGRect(x: 0, y: 1, width: bounds.width, height: max(0, labelY - 2))
        let leading = sliderCell.railInset
        let trailing = bounds.maxX - leading
        caption.frame = CGRect(x: leading, y: labelY, width: max(0, trailing - leading - valueWidth - 2), height: labelHeight)
        reading.frame = CGRect(x: trailing - valueWidth, y: labelY, width: valueWidth, height: labelHeight)
    }
}

/// Align the visible strokes of the first and last letters with the track.
/// Font advances include side bearings and can differ even between “50%” and “100%”.
@MainActor
private final class StyleSliderLabel: NSTextField {
    override func draw(_ dirtyRect: NSRect) {
        guard let font, let graphics = NSGraphicsContext.current else { return }
        let text = NSAttributedString(string: stringValue, attributes: [
            .font: font, .foregroundColor: textColor ?? .labelColor
        ])
        let line = CTLineCreateWithAttributedString(text)
        let ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        guard !ink.isEmpty else { return }
        let x = alignment == .right ? bounds.maxX - ink.maxX : bounds.minX - ink.minX
        let baseline = (bounds.height - font.ascender - font.descender) / 2
        let context = graphics.cgContext
        context.saveGState()
        if graphics.isFlipped {
            context.translateBy(x: 0, y: bounds.height)
            context.scaleBy(x: 1, y: -1)
        }
        context.textMatrix = .identity
        context.textPosition = CGPoint(x: x, y: baseline.rounded())
        CTLineDraw(line, context)
        context.restoreGState()
    }
}

@MainActor
private final class StyleSliderCell: NSSliderCell {
    private static let thumbDiameter: CGFloat = 10
    // Keep the mouse travel defined by AppKit. The rail ends at the outside of
    // the visible thumb at either extreme, so the entire reading stays aligned.
    var railInset: CGFloat { max(0, (knobThickness - Self.thumbDiameter) / 2) }

    override func drawBar(inside rect: NSRect, flipped: Bool) {
        let knob = knobRect(flipped: flipped)
        // AppKit can inset the bar rectangle independently of the knob travel.
        // Use the same control bounds as the labels and native knob endpoints.
        let span = controlView?.bounds ?? rect
        let inset = min(railInset, span.width / 2)
        let track = CGRect(x: span.minX + inset, y: rect.midY - 1.5,
                           width: span.width - 2 * inset, height: 3)
        let path = NSBezierPath(roundedRect: track, xRadius: 1.5, yRadius: 1.5)
        NSColor.labelColor.withAlphaComponent(0.19).setFill()
        path.fill()
        let end = min(max(knob.midX, track.minX), track.maxX)
        if end > track.minX {
            let filled = CGRect(x: track.minX, y: track.minY, width: end - track.minX, height: track.height)
            NSColor.labelColor.withAlphaComponent(0.63).setFill()
            NSBezierPath(roundedRect: filled, xRadius: 1.5, yRadius: 1.5).fill()
        }
    }

    override func drawKnob(_ rect: NSRect) {
        let radius = Self.thumbDiameter / 2
        let knob = CGRect(x: rect.midX - radius, y: rect.midY - radius,
                          width: Self.thumbDiameter, height: Self.thumbDiameter)
        let path = NSBezierPath(ovalIn: knob.insetBy(dx: 0.5, dy: 0.5))
        NSColor(white: 0.99, alpha: 1).setFill()
        path.fill()
        NSColor.black.withAlphaComponent(0.42).setStroke()
        path.lineWidth = 1
        path.stroke()
    }
}

@MainActor
private enum StyleTile {
    static let side: CGFloat = 18

    static func frame(atX x: CGFloat, centerY: CGFloat, highlighted: Bool) -> CGRect {
        let rect = CGRect(x: floor(x), y: floor(centerY - side / 2), width: side, height: side)
        return highlighted ? rect.insetBy(dx: 1, dy: 1) : rect
    }

    static func draw(in rect: CGRect, fill: NSColor, border: NSColor) {
        let path = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 4, yRadius: 4)
        fill.setFill()
        path.fill()
        border.setStroke()
        path.lineWidth = 1
        path.stroke()
    }

    static func drawSymbol(_ name: String, in rect: CGRect, size: CGFloat, weight: NSFont.Weight, color: NSColor) {
        let config = NSImage.SymbolConfiguration(pointSize: size, weight: weight)
            .applying(.init(paletteColors: [color]))
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(config) else { return }
        let frame = CGRect(x: rect.midX - image.size.width / 2, y: rect.midY - image.size.height / 2,
                           width: image.size.width, height: image.size.height)
        image.draw(in: frame, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }
}

@MainActor
private final class StyleFillButton: NSButton {
    override func draw(_ dirtyRect: NSRect) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font ?? NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: NSColor.labelColor
        ]
        let text = title as NSString
        let size = text.size(withAttributes: attributes)
        let gap: CGFloat = 5
        let x = floor((bounds.width - StyleTile.side - gap - size.width) / 2)
        let tile = StyleTile.frame(atX: x, centerY: bounds.midY, highlighted: isHighlighted)
        let checked = state == .on
        StyleTile.draw(in: tile, fill: checked ? .labelColor : .labelColor.withAlphaComponent(0.08),
                       border: checked ? .labelColor : .secondaryLabelColor)
        if checked {
            let ink: NSColor = LightAppearance.usesLight(effectiveAppearance) ? .white : .black
            StyleTile.drawSymbol("checkmark", in: tile, size: 10, weight: .bold, color: ink)
        }
        text.draw(at: CGPoint(x: x + StyleTile.side + gap, y: floor(bounds.midY - size.height / 2)),
                  withAttributes: attributes)
    }
}

@MainActor
private final class StyleColorWell: NSButton {
    let swatch: AnnotationPalette.Swatch?

    init(swatch: AnnotationPalette.Swatch?) {
        self.swatch = swatch
        super.init(frame: .zero)
        title = ""
        isBordered = false
        setButtonType(.momentaryPushIn)
        let name = swatch.map { $0.name + "色" } ?? "自定义颜色"
        setAccessibilityLabel(name)
        setAccessibilityIdentifier(swatch.map { "annotation-style-color-" + $0.hex } ?? "annotation-style-custom")
        toolTip = name
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ dirtyRect: NSRect) {
        let tile = StyleTile.frame(atX: bounds.midX - StyleTile.side / 2, centerY: bounds.midY,
                                   highlighted: isHighlighted)
        guard let color = swatch?.color else {
            StyleTile.drawSymbol("paintpalette.fill", in: tile, size: 16, weight: .medium, color: .labelColor)
            return
        }
        StyleTile.draw(in: tile, fill: color, border: .labelColor.withAlphaComponent(0.21))
        if state == .on {
            StyleTile.drawSymbol("checkmark", in: tile, size: 10, weight: .bold, color: Self.contrastingInk(on: color))
        }
    }

    private static func contrastingInk(on color: NSColor) -> NSColor {
        let rgb = color.usingColorSpace(.sRGB) ?? .white
        func linear(_ component: CGFloat) -> CGFloat {
            component <= 0.04045 ? component / 12.92 : pow((component + 0.055) / 1.055, 2.4)
        }
        let luminance = 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent)
            + 0.0722 * linear(rgb.blueComponent)
        return luminance > 0.179 ? .black : .white
    }
}

/// Local to the overlay so changing a colour never takes ownership of the app's shared colour panel.
private struct StyleColorEditor: View {
    @State private var components: [Double]
    @State private var hex: String
    let onChange: (NSColor) -> Void

    init(color: NSColor, onChange: @escaping (NSColor) -> Void) {
        let rgb = color.usingColorSpace(.sRGB) ?? .white
        _components = State(initialValue: [rgb.redComponent, rgb.greenComponent, rgb.blueComponent])
        _hex = State(initialValue: AnnotationDefaults.hexString(of: rgb))
        self.onChange = onChange
    }

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(Color(nsColor: color)).frame(width: 16, height: 16)
                    .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(.primary.opacity(0.2)) }
                Text("#").foregroundStyle(.secondary)
                TextField("RRGGBB", text: $hex).textFieldStyle(.roundedBorder)
                    .font(.system(size: 11, design: .monospaced))
                    .accessibilityLabel("十六进制颜色")
                    .onSubmit { applyHex() }
            }
            ForEach(0..<3) { index in
                HStack(spacing: 8) {
                    let name = ["红", "绿", "蓝"][index]
                    Text(name)
                    Slider(value: Binding(get: { components[index] }, set: { value in
                        components[index] = value
                        hex = AnnotationDefaults.hexString(of: color)
                        onChange(color)
                    }), in: 0...1, step: 1 / 255).accessibilityLabel(name)
                    Text("\(Int((components[index] * 255).rounded()))").monospacedDigit()
                        .frame(width: 24, alignment: .trailing)
                }
            }
        }
        .padding(12).font(.system(size: 11)).controlSize(.small).tint(.primary)
        .frame(width: 226, height: 132)
    }

    private var color: NSColor {
        NSColor(srgbRed: components[0], green: components[1], blue: components[2], alpha: 1)
    }
    private func applyHex() {
        if let rgb = AnnotationDefaults.parseHex(hex) {
            components = [rgb.redComponent, rgb.greenComponent, rgb.blueComponent]
            onChange(rgb)
        }
        hex = AnnotationDefaults.hexString(of: color)
    }
}
