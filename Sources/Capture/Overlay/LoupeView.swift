import AppKit

/// A 23-by-23 sampling grid. The pointer pixel remains centred even when the
/// sampled rectangle extends past a display edge. Screen coordinates, the
/// colour name and the sRGB hex are painted over the grid.
final class LoupeView: NSView {
    static let side: CGFloat = 120
    private static let cell: CGFloat = 5
    static let gap: CGFloat = 10
    static let shadowMargin: CGFloat = 1
    private static let gridSize = 23
    var magnifiedImage: CGImage? { didSet { if magnifiedImage !== oldValue { needsDisplay = true; lastPixel = nil } } }
    var imageScale: CGSize = .zero { didSet { if imageScale != oldValue { needsDisplay = true } } }
    var point: CGPoint? {
        didSet {
            guard point != oldValue else { return }
            lastInvalidationRectForTesting = Self.invalidationRect(from: oldValue, to: point, in: bounds)
            if let dirty = lastInvalidationRectForTesting { setNeedsDisplay(dirty) }
        }
    }
    private(set) var lastInvalidationRectForTesting: CGRect?
    private var lastPixel: (x: Int, y: Int, color: PickedColor)?
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    static func cardRect(for point: CGPoint, in bounds: CGRect) -> CGRect {
        let width = min(side, bounds.width), height = min(side, bounds.height)
        let left = point.x - gap - width
        let above = point.y + gap
        let x = left >= bounds.minX ? left : point.x + gap
        let y = above + height <= bounds.maxY ? above : point.y - gap - height
        return CGRect(x: min(max(x, bounds.minX), bounds.maxX - width),
                      y: min(max(y, bounds.minY), bounds.maxY - height), width: width, height: height)
    }

    func sourceRect(for point: CGPoint, in bounds: CGRect) -> CGRect {
        let px = floor((point.x - bounds.minX) * imageScale.width)
        let py = floor((bounds.maxY - point.y) * imageScale.height)
        let x = min(max(0, px), CGFloat(max(0, (magnifiedImage?.width ?? 1) - 1)))
        let y = min(max(0, py), CGFloat(max(0, (magnifiedImage?.height ?? 1) - 1)))
        let radius = CGFloat(Self.gridSize / 2)
        return CGRect(x: x - radius, y: y - radius, width: CGFloat(Self.gridSize), height: CGFloat(Self.gridSize))
    }
    static func paintRect(for point: CGPoint, in bounds: CGRect) -> CGRect {
        cardRect(for: point, in: bounds).insetBy(dx: -shadowMargin, dy: -shadowMargin)
    }
    static func invalidationRect(from old: CGPoint?, to new: CGPoint?, in bounds: CGRect) -> CGRect? {
        let dirty = [old, new].compactMap { $0 }.reduce(CGRect.null) { $0.union(paintRect(for: $1, in: bounds)) }
        return dirty.isNull ? nil : dirty.intersection(bounds)
    }
    private func sampledColor(_ image: CGImage, x: Int, y: Int) -> PickedColor? {
        if let lastPixel, lastPixel.x == x, lastPixel.y == y { return lastPixel.color }
        guard let crop = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)),
              let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        context.draw(crop, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let color = PickedColor(red: Int(data[0]), green: Int(data[1]), blue: Int(data[2]))
        lastPixel = (x, y, color)
        return color
    }
    override func draw(_ dirtyRect: NSRect) {
        guard let point, let image = magnifiedImage, let cg = NSGraphicsContext.current?.cgContext else { return }
        let card = Self.cardRect(for: point, in: bounds)
        guard card.intersects(dirtyRect) else { return }
        let size = CGFloat(Self.gridSize) * Self.cell
        let picture = CGRect(x: card.midX - size / 2, y: card.midY - size / 2, width: size, height: size)
        let source = sourceRect(for: point, in: bounds)
        let visible = source.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        cg.saveGState()
        cg.clip(to: card)
        SelectionBorderStyle.plateColor.setFill()
        card.fill()
        NSColor(white: 0.25, alpha: 1).setFill()
        picture.fill()
        if !visible.isEmpty, let cropped = image.cropping(to: visible) {
            let frame = CGRect(x: picture.minX + (visible.minX - source.minX) * Self.cell,
                               y: picture.maxY - (visible.maxY - source.minY) * Self.cell,
                               width: visible.width * Self.cell, height: visible.height * Self.cell)
            cg.interpolationQuality = .none
            cg.draw(cropped, in: frame)
        }
        let grid = NSBezierPath()
        for index in 0...Self.gridSize {
            let delta = CGFloat(index) * Self.cell
            grid.move(to: CGPoint(x: picture.minX + delta, y: picture.minY))
            grid.line(to: CGPoint(x: picture.minX + delta, y: picture.maxY))
            grid.move(to: CGPoint(x: picture.minX, y: picture.minY + delta))
            grid.line(to: CGPoint(x: picture.maxX, y: picture.minY + delta))
        }
        NSColor.white.withAlphaComponent(0.28).setStroke()
        grid.lineWidth = 0.4
        grid.stroke()
        NSColor.white.withAlphaComponent(0.16).setFill()
        CGRect(x: picture.midX - 2.5, y: picture.minY, width: 5, height: size).fill()
        CGRect(x: picture.minX, y: picture.midY - 2.5, width: size, height: 5).fill()
        let target = NSBezierPath(rect: CGRect(x: picture.midX - 2.5, y: picture.midY - 2.5, width: 5, height: 5))
        SelectionBorderStyle.borderColor.setStroke()
        target.lineWidth = 1.3
        target.stroke()
        let x = min(max(0, Int(source.midX)), image.width - 1)
        let y = min(max(0, Int(source.midY)), image.height - 1)
        if let color = sampledColor(image, x: x, y: y) {
            drawLabel(Self.name(of: color), size: 12.5, at: CGPoint(x: card.midX, y: card.maxY - 17))
            drawLabel("\(Int(point.x.rounded())),\(Int((bounds.maxY - point.y).rounded()))", size: 9, at: CGPoint(x: card.minX + 29, y: card.minY + 3))
            drawLabel(color.hex, size: 9, at: CGPoint(x: card.maxX - 31, y: card.minY + 3))
        }
        cg.restoreGState()
    }
    private func drawLabel(_ text: String, size: CGFloat, at center: CGPoint) {
        let font = NSFont.monospacedDigitSystemFont(ofSize: size, weight: .semibold)
        let string = text as NSString
        let base: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.black]
        let position = CGPoint(x: center.x - string.size(withAttributes: base).width / 2, y: center.y)
        var outline = base
        outline[.strokeWidth] = -17
        outline[.strokeColor] = NSColor.white
        string.draw(at: position, withAttributes: outline)
        string.draw(at: position, withAttributes: base)
    }
    private static func name(of color: PickedColor) -> String {
        let components = [color.red, color.green, color.blue]
        let maxValue = components.max() ?? 0, minValue = components.min() ?? 0
        if maxValue < 32 { return "黑色" }
        if minValue > 232 { return "白色" }
        if maxValue - minValue < 22 { return "灰色" }
        let rgb = NSColor(srgbRed: CGFloat(color.red)/255, green: CGFloat(color.green)/255, blue: CGFloat(color.blue)/255, alpha: 1)
        let hue = rgb.hueComponent * 360
        switch hue {
        case 0..<17, 345...360: return "红色"
        case 17..<43: return "橙色"
        case 43..<68: return "黄色"
        case 68..<165: return "绿色"
        case 165..<195: return "青色"
        case 195..<258: return "蓝色"
        case 258..<300: return "紫色"
        default: return "粉色"
        }
    }
}
