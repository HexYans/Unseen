import AppKit
import SwiftUI

/// The fixed annotation palette: six standards instead of a full colour wheel.
///
/// The values are fixed sRGB constants rather than `systemRed`/`systemOrange`:
/// the same colour has to rasterise identically in the overlay (dark
/// appearance) and in the exported bitmap (no appearance), and a small palette
/// is faster to pick from than the system colour panel.
enum AnnotationPalette {
    struct Swatch {
        let name: String
        let hex: String
        let color: NSColor

        var markColor: Color {
            let luminance = 0.2126 * color.redComponent + 0.7152 * color.greenComponent + 0.0722 * color.blueComponent
            return luminance > 0.58 ? .black : .white
        }
    }

    static let swatches: [Swatch] = [
        Swatch(name: "红", hex: "FF3B30", color: fixed(0xFF3B30)),
        Swatch(name: "橙", hex: "FF9500", color: fixed(0xFF9500)),
        Swatch(name: "黄", hex: "FFCC00", color: fixed(0xFFCC00)),
        Swatch(name: "绿", hex: "34C759", color: fixed(0x34C759)),
        Swatch(name: "蓝", hex: "007AFF", color: fixed(0x007AFF)),
        Swatch(name: "紫", hex: "AF52DE", color: fixed(0xAF52DE))
    ]

    /// The swatch shown as selected for a colour. The six fixed colours are the
    /// only choices now, but each tool still has its own built-in sRGB default
    /// (`AnnotationTool.defaultColor`) and older preferences may hold a custom
    /// hex, so snap to the nearest standard within a small RGB distance instead
    /// of showing no selection at all. Beyond that distance nothing is marked.
    // The annotation accessory has five 16 pt ink wells and one custom well.
    static let overlaySwatches = [
        Swatch(name: "红", hex: "FF0000", color: fixed(0xFF0000)),
        Swatch(name: "粉", hex: "EC6896", color: fixed(0xEC6896)),
        Swatch(name: "蓝", hex: "4BA7D3", color: fixed(0x4BA7D3)),
        Swatch(name: "黄", hex: "F8D169", color: fixed(0xF8D169)),
        Swatch(name: "绿", hex: "48A150", color: fixed(0x48A150))
    ]

    static func closestSwatch(to color: NSColor, in palette: [Swatch] = swatches) -> Swatch? {
        guard let color = color.usingColorSpace(.sRGB) else { return nil }
        var best: (swatch: Swatch, distance: CGFloat)?
        for swatch in palette {
            guard let candidate = swatch.color.usingColorSpace(.sRGB) else { continue }
            let red = color.redComponent - candidate.redComponent
            let green = color.greenComponent - candidate.greenComponent
            let blue = color.blueComponent - candidate.blueComponent
            let distance = red * red + green * green + blue * blue
            if distance < (best?.distance ?? .infinity) {
                best = (swatch, distance)
            }
        }
        // 0.09 ≈ a 0.17 average channel difference; every built-in tool colour
        // lands well inside this, while a clearly custom colour does not.
        guard let best, best.distance <= 0.09 else { return nil }
        return best.swatch
    }

    private static func fixed(_ hex: UInt32) -> NSColor {
        NSColor(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: 1
        )
    }
}

/// One row of fixed colour chips. Shared by the overlay style popover and
/// 设置 → 标注 → 默认颜色 so both offer the same six options. Selection is a
/// neutral ring, not the accent blue.
struct AnnotationColorSwatches: View {
    var selected: NSColor?
    var swatchSize: CGFloat = 18
    var palette = AnnotationPalette.swatches
    var onSelect: (NSColor) -> Void

    var body: some View {
        let selectedSwatch = selected.flatMap { AnnotationPalette.closestSwatch(to: $0, in: palette) }
        HStack(spacing: 6) {
            ForEach(palette, id: \.hex) { swatch in
                let isSelected = selectedSwatch?.hex == swatch.hex
                Button {
                    onSelect(swatch.color)
                } label: {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Color(nsColor: swatch.color))
                        .frame(width: swatchSize, height: swatchSize)
                        .overlay {
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .strokeBorder(
                                    isSelected
                                        ? Color.primary.opacity(0.75)
                                        : Color.primary.opacity(0.14),
                                    lineWidth: 1
                                )
                            if isSelected {
                                Image(systemName: "checkmark")
                                    .font(.system(size: swatchSize * 0.55, weight: .bold))
                                    .foregroundStyle(swatch.markColor)
                            }
                        }
                }
                .buttonStyle(.plain)
                .help("\(swatch.name) #\(swatch.hex)")
                .accessibilityLabel(swatch.name)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
    }
}

/// A two-row accessory matching the editor’s compact size/opacity controls
/// and two rows of round ink wells. It also permits a custom colour.
struct AnnotationStylePanel: View {
    let tool: AnnotationTool
    @State private var style: AnnotationStyle
    private let onChange: (AnnotationStyle) -> Void

    init(tool: AnnotationTool, style: AnnotationStyle, onChange: @escaping (AnnotationStyle) -> Void) {
        self.tool = tool
        _style = State(initialValue: style)
        self.onChange = onChange
    }

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                if tool.supportsFontSize {
                    adjustment("字号", key: \.fontSize, range: AnnotationStyle.fontSizeRange)
                } else if tool.supportsLineWidth {
                    adjustment("粗细", key: \.lineWidth, range: AnnotationStyle.lineWidthRange)
                }
                if tool.supportsOpacity {
                    adjustment("透明度", key: \.opacity, range: AnnotationStyle.opacityRange, percent: true)
                } else {
                    HStack(spacing: 4) {
                        Text("颜色").foregroundStyle(.secondary)
                        Text("#" + AnnotationDefaults.hexString(of: style.nsColor).trimmingCharacters(in: CharacterSet(charactersIn: "#")))
                            .monospacedDigit()
                    }.font(.system(size: 10))
                }
            }
            .frame(width: 130, alignment: .leading)
            Divider().frame(height: 30)
            Grid(horizontalSpacing: 5, verticalSpacing: 3) {
                GridRow {
                    ForEach(AnnotationPalette.overlaySwatches.prefix(3), id: \.hex) { well($0) }
                }
                GridRow {
                    ForEach(AnnotationPalette.overlaySwatches.suffix(2), id: \.hex) { well($0) }
                    ColorPicker("", selection: Binding(
                        get: { Color(nsColor: style.nsColor) },
                        set: { newValue in var next = style; next.color = NSColor(newValue); update(next) }
                    ), supportsOpacity: false)
                    .labelsHidden()
                    .controlSize(.mini)
                    .opacity(0.02)
                    .frame(width: 19, height: 18)
                    .clipped()
                    .overlay {
                        Circle()
                            .fill(AngularGradient(colors: [.red, .orange, .yellow, .green, .cyan, .blue, .purple, .red], center: .center))
                            .overlay { Circle().fill(Color(nsColor: style.nsColor)).padding(3) }
                            .overlay { Circle().strokeBorder(.white.opacity(0.4), lineWidth: 0.6) }
                            .frame(width: 16, height: 16)
                            .allowsHitTesting(false)
                    }
                    .help("自定义颜色").accessibilityLabel("自定义颜色")
                }
            }
            Divider().frame(height: 30)
            Button {
                update(.defaultStyle(for: tool))
            } label: {
                Image(systemName: "arrow.counterclockwise").frame(width: 22, height: 28)
            }
            .buttonStyle(.plain).help("恢复默认样式").accessibilityLabel("恢复默认样式")
        }
        .padding(.horizontal, 12)
        .frame(width: 292, height: 50)
        .background(Color(white: 0.18))
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
    }

    private func well(_ swatch: AnnotationPalette.Swatch) -> some View {
        let selected = AnnotationPalette.closestSwatch(to: style.nsColor, in: AnnotationPalette.overlaySwatches)?.hex == swatch.hex
        return Button {
            var next = style
            next.color = swatch.color
            update(next)
        } label: {
            Circle().fill(Color(nsColor: swatch.color))
                .overlay { Circle().strokeBorder(.white.opacity(selected ? 1 : 0.20), lineWidth: selected ? 2 : 0.6) }
                .frame(width: 16, height: 16).frame(width: 19, height: 18)
        }
        .buttonStyle(.plain)
        .help(swatch.name + " #" + swatch.hex)
        .accessibilityLabel(swatch.name)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func adjustment(_ label: String, key: WritableKeyPath<AnnotationStyle, CGFloat>,
                            range: ClosedRange<CGFloat>, percent: Bool = false) -> some View {
        HStack(spacing: 4) {
            Text(label).frame(width: 31, alignment: .leading)
            Slider(value: Binding(
                get: { Double(style[keyPath: key]) },
                set: { value in var next = style; next[keyPath: key] = CGFloat(value); update(next) }
            ), in: Double(range.lowerBound)...Double(range.upperBound))
            .controlSize(.mini).frame(width: 58).accessibilityLabel(label)
            Text(percent ? String(format: "%.0f%%", style[keyPath: key] * 100) : String(format: "%.1f", style[keyPath: key]))
                .monospacedDigit().frame(width: 30, alignment: .trailing)
        }.font(.system(size: 10)).frame(height: 17)
    }
    private func update(_ next: AnnotationStyle) {
        style = next.clamped(for: tool)
        onChange(style)
    }
}

@MainActor
final class AnnotationStylePanelController: NSViewController {
    private let tool: AnnotationTool
    private let style: AnnotationStyle
    private let onChange: (AnnotationStyle) -> Void

    init(
        tool: AnnotationTool,
        style: AnnotationStyle,
        onChange: @escaping (AnnotationStyle) -> Void
    ) {
        self.tool = tool
        self.style = style
        self.onChange = onChange
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        let hosting = NSHostingView(rootView: AnnotationStylePanel(tool: tool, style: style, onChange: onChange))
        view = hosting
        preferredContentSize = hosting.fittingSize
    }
}
