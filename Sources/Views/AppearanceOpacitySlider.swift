import AppKit
import Carbon.HIToolbox
import SwiftUI

struct AppearanceOpacitySlider: NSViewRepresentable {
    @Binding var value: Double
    let label: String
    let isEnabled: Bool

    func makeNSView(context: Context) -> AppearanceOpacitySliderControl {
        AppearanceOpacitySliderControl(frame: .zero)
    }

    func updateNSView(_ slider: AppearanceOpacitySliderControl, context: Context) {
        slider.onChange = { value = $0 }
        slider.setAccessibilityLabel(label)
        slider.isEnabled = isEnabled
        if slider.doubleValue != value { slider.doubleValue = value }
    }
}

/// Uses the same linear span for drawing and input, including the two endpoints.
final class AppearanceOpacitySliderControl: NSSlider {
    private static let thumbRadius: CGFloat = 7
    private static let inset = thumbRadius + 1
    private var dragOffset: CGFloat?
    var onChange: ((Double) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        minValue = 0
        maxValue = 1
        isContinuous = true
        focusRingType = .none
        target = self
        action = #selector(reportValue)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var doubleValue: Double {
        didSet {
            setAccessibilityValueDescription(SettingsView.percentLabel(doubleValue))
            needsDisplay = true
        }
    }

    private var rail: CGRect {
        let inset = min(Self.inset, bounds.width / 2)
        return CGRect(x: bounds.minX + inset, y: bounds.midY - 1.5, width: bounds.width - 2 * inset, height: 3)
    }

    var thumbX: CGFloat { rail.minX + doubleValue * rail.width }

    func value(at x: CGFloat) -> Double {
        guard rail.width > 0 else { return doubleValue }
        return min(1, max(0, ((x - rail.minX) / rail.width * 100).rounded() / 100))
    }

    override func draw(_ dirtyRect: NSRect) {
        let rail = rail
        NSColor.labelColor.withAlphaComponent(0.17).setFill()
        NSBezierPath(roundedRect: rail, xRadius: 1.5, yRadius: 1.5).fill()
        if doubleValue > 0 {
            let filled = CGRect(x: rail.minX, y: rail.minY, width: thumbX - rail.minX, height: rail.height)
            NSColor.labelColor.withAlphaComponent(0.54).setFill()
            NSBezierPath(roundedRect: filled, xRadius: 1.5, yRadius: 1.5).fill()
        }
        let radius = Self.thumbRadius
        let knob = NSBezierPath(ovalIn: CGRect(x: thumbX - radius, y: bounds.midY - radius,
                                              width: 2 * radius, height: 2 * radius))
        NSColor(white: dragOffset == nil ? 0.98 : 0.89, alpha: 1).setFill()
        knob.fill()
        NSColor.black.withAlphaComponent(0.26).setStroke()
        knob.lineWidth = 0.75
        knob.stroke()
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        window?.makeFirstResponder(self)
        let x = convert(event.locationInWindow, from: nil).x
        let offset = x - thumbX
        dragOffset = abs(offset) <= Self.thumbRadius ? offset : 0
        if abs(offset) > Self.thumbRadius { apply(value(at: x)) }
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let dragOffset else { return }
        let x = convert(event.locationInWindow, from: nil).x - dragOffset
        apply(value(at: x))
    }

    override func mouseUp(with event: NSEvent) {
        dragOffset = nil
        needsDisplay = true
    }

    override func keyDown(with event: NSEvent) {
        guard isEnabled else { return }
        switch Int(event.keyCode) {
        case kVK_LeftArrow, kVK_DownArrow: _ = accessibilityPerformDecrement()
        case kVK_RightArrow, kVK_UpArrow: _ = accessibilityPerformIncrement()
        case kVK_Home: apply(0)
        case kVK_End: apply(1)
        default: super.keyDown(with: event)
        }
    }

    override func accessibilityPerformIncrement() -> Bool { adjust(by: 1) }
    override func accessibilityPerformDecrement() -> Bool { adjust(by: -1) }

    private func adjust(by percent: Double) -> Bool {
        guard isEnabled else { return false }
        apply(min(1, max(0, ((doubleValue * 100).rounded() + percent) / 100)))
        return true
    }

    private func apply(_ value: Double) {
        guard isEnabled, value != doubleValue else { return }
        doubleValue = value
        sendAction(action, to: target)
    }

    @objc private func reportValue() { onChange?(doubleValue) }
}
