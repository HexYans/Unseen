import AppKit
import SwiftUI

/// Fixed sRGB inks keep the overlay, preferences and exported image in agreement.
enum AnnotationPalette {
    struct Swatch {
        let name: String
        let hex: String
        let color: NSColor

        init(_ name: String, _ rgb: UInt32) {
            self.name = name
            hex = String(format: "%06X", rgb)
            color = fixed(rgb)
        }

        var markColor: Color {
            let luminance = 0.2126 * color.redComponent + 0.7152 * color.greenComponent + 0.0722 * color.blueComponent
            return luminance > 0.58 ? .black : .white
        }
    }

    private static let red = Swatch("红", 0xFF3B30)
    private static let orange = Swatch("橙", 0xFF9500)
    private static let yellow = Swatch("黄", 0xFFCC00)
    private static let green = Swatch("绿", 0x34C759)
    private static let blue = Swatch("蓝", 0x007AFF)
    private static let purple = Swatch("紫", 0xAF52DE)

    static let swatches = [red, orange, yellow, green, blue, purple]

    static let overlaySwatches: [Swatch] = [
        red, orange, yellow, green, Swatch("青", 0x32ADE6), blue, purple, Swatch("粉", 0xFF2D55),
        Swatch("黑", 0x000000), Swatch("灰", 0x8E8E93), Swatch("白", 0xFFFFFF)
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

/// Fixed colour chips for the annotation defaults in Settings.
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
