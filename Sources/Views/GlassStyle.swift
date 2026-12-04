import AppKit
import Observation
import SwiftUI

/// Liquid Glass (macOS 26+) with a graceful fallback for older systems.
///
/// Everything that wants a glass surface goes through here, so the app still
/// builds and looks reasonable on macOS 14/15 where `glassEffect` does not
/// exist.
/// Read while views are built, so the 外观 → 主题风格 choice takes effect
/// without threading settings through every call site.
@MainActor
enum AppearanceRuntime {
    static var useGlass = true
    private static let dark = NSAppearance(named: .darkAqua)!
    private static let light = NSAppearance(named: .aqua)!
    private static let state = AppearanceState()
    private static var appearanceObservation: NSKeyValueObservation?
    private(set) static var theme: AppAppearanceTheme = .system
    static var overrideAppearance: NSAppearance? {
        switch theme {
        case .system: nil
        case .light: light
        case .dark: dark
        }
    }
    static var appearance: NSAppearance { overrideAppearance ?? NSApp.effectiveAppearance }
    static var colorScheme: ColorScheme { state.colorScheme }

    static func applyTheme(_ theme: AppAppearanceTheme) {
        if appearanceObservation == nil {
            appearanceObservation = NSApp.observe(\.effectiveAppearance, options: [.new]) { _, _ in
                Task { @MainActor in refreshColorScheme() }
            }
        }
        self.theme = theme
        if NSApp.appearance?.name != overrideAppearance?.name {
            NSApp.appearance = overrideAppearance
        }
        NSApp.mainMenu?.appearance = overrideAppearance
        refreshColorScheme()
    }

    private static func refreshColorScheme() {
        let scheme: ColorScheme = LightAppearance.usesLight(appearance) ? .light : .dark
        if state.colorScheme != scheme { state.colorScheme = scheme }
    }
    /// When true every glyph is grey and the selection is the only colour.
    static var monochromeIcons = true
    /// Mirrors 外观 → 背景. Glass surfaces read it while they are built, so the
    /// three background tiers do not have to be threaded through every call.
    /// 纯色 turns every glass surface into an opaque card.
    static var backgroundStyle: AppBackgroundStyle {
        get { state.backgroundStyle }
        set { state.backgroundStyle = newValue }
    }
}

@MainActor
@Observable
private final class AppearanceState {
    var colorScheme: ColorScheme = .light
    var backgroundStyle: AppBackgroundStyle = .defaultValue
}

enum LightAppearance {
    static let glass = NSColor(srgbRed: 0.955, green: 0.956, blue: 0.962, alpha: 1)
    static let card = NSColor(srgbRed: 0.943, green: 0.948, blue: 0.957, alpha: 1)
    static let solid = NSColor(srgbRed: 0.918, green: 0.923, blue: 0.933, alpha: 1)
    static let blurWash = NSColor(srgbRed: 0.922, green: 0.922, blue: 0.924, alpha: 1)
    static let imageToolbarFloor: CGFloat = 0.81

    static func usesLight(_ appearance: NSAppearance) -> Bool {
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .aqua
    }
}

extension View {
    /// One-stop glass background. Kept as a modifier for call sites that want a
    /// surface without owning a `GlassSurface` view; it shares the exact same
    /// AppKit implementation.
    func glassSurface(
        cornerRadius: CGFloat = 16,
        tint: Color? = nil,
        interactive: Bool = false,
        fillOpacity: Double = 0
    ) -> some View {
        background(
            GlassSurface(
                cornerRadius: cornerRadius,
                style: .surface,
                interactive: interactive,
                tint: tint,
                fillOpacity: fillOpacity
            )
        )
    }
}

/// Independent background opacities observed by the window and the panels.
@MainActor
@Observable
final class GlassOpacityRuntime {
    static let shared = GlassOpacityRuntime()
    static let range: ClosedRange<Double> = 0...1
    static let defaultValue: Double = 0.85
    static let panelDefaultValue: Double = 0.30

    private(set) var windowOpacity = defaultValue
    private(set) var panelOpacity = panelDefaultValue

    func apply(_ value: Double) {
        let opacity = AppSettings.clampedGlassOpacity(value)
        if opacity != windowOpacity { windowOpacity = opacity }
    }

    func applyPanel(_ value: Double) {
        let opacity = AppSettings.clampedPanelOpacity(value)
        if opacity != panelOpacity { panelOpacity = opacity }
    }
}

enum GlassWash {
    static let slab: Double = 0.20
    static let inset: Double = 0.10
    static let plateFloor: Double = 0.59

    @MainActor
    static func fill(_ amount: Double) -> Color {
        Color(nsColor: .windowBackgroundColor)
            .opacity(amount * GlassOpacityRuntime.shared.panelOpacity)
    }
}

struct PanelBackground: View {
    let shape: RoundedRectangle
    let style: AppBackgroundStyle
    var wash: Double = 1
    var stroke: Color = SelectionStyle.stroke

    var body: some View {
        let opacity = style == .solid ? 1 : wash * GlassOpacityRuntime.shared.panelOpacity
        shape.fill(Color(nsColor: GlassSurfaceFactory.adaptiveCardColor).opacity(opacity))
            .overlay {
                if style == .solid {
                    shape.strokeBorder(stroke, lineWidth: 1)
                }
            }
            .allowsHitTesting(false)
    }
}

/// The two official AppKit glass styles, laid out by what they are for.
///
/// * `.regular` — the window's own back layer. Its job is to sit on the desktop
///   and give the window a glass body.
/// * `.clear` / `.thin` — **every in-window surface**: the three columns and
///   each `GroupSlab`. They are drawn on top of the window's glass, so the
///   `.regular` material would stack a second heavy tint onto the first and
///   read as an opaque dark card (measured: 0.39 grey over a photo wallpaper,
///   i.e. no visible wallpaper structure). `.clear` is Apple's style for glass
///   over already-rich content and transmits the backdrop instead.
///
/// `NSGlassEffectView` only exposes `.regular` and `.clear`; `.thin` is the
/// historical name for the nested-slab variant and maps to `.clear`.
enum GlassStyleKind: String, CaseIterable, Sendable {
    case regular
    case clear
    case thin

    @available(macOS 26.0, *)
    var appKitStyle: NSGlassEffectView.Style {
        switch self {
        case .regular: .regular
        case .clear, .thin: .clear
        }
    }

    /// The style used by everything that sits *inside* the window.
    static let surface: GlassStyleKind = .clear
}

/// A reusable Liquid Glass surface.
///
/// macOS 26+ uses the official `NSGlassEffectView`; macOS 14/15 (and 经典 theme
/// mode) fall back to `NSVisualEffectView`. Two further fallbacks keep the app
/// honest:
///
/// * **纯色 background** paints an opaque card — glass over an opaque window
///   would either look transparent (broken) or sample nothing.
/// * **Offscreen rendering** (no window, e.g. `cacheDisplay(in:to:)` in the
///   self test) also paints an opaque card, because a glass/blur layer rendered
///   without a window-server composite comes out black or fully transparent.
///
/// Only large containers use this. Never one per row: each glass view is a
/// separate compositor pass.
struct GlassSurface: View {
    var cornerRadius: CGFloat = 12
    var style: GlassStyleKind = .surface
    var interactive: Bool = false
    var tint: Color?
    /// A neutral wash drawn inside the glass. This is what visually separates a
    /// nested slab from the card behind it without a second opaque layer.
    var fillOpacity: Double = 0
    var plateAlpha: Double = 0.20
    /// Toolbars over images have their own material, independent of window appearance.
    var usesImageMaterial: Bool = false
    var backgroundStyle: AppBackgroundStyle?
    /// How the material samples its backdrop. See
    /// `GlassSurfaceFactory.makeBackdrop(blending:)`: `.behindWindow` (the
    /// default) samples the desktop through the window, which is right for a
    /// window-level surface. A plate that floats **over content inside the same
    /// window** — the pinned-image toolbar over the pinned picture — has to
    /// pass `.withinWindow`, or it samples the desktop behind a transparent
    /// panel and the picture it sits on never shows through.
    var blending: NSVisualEffectView.BlendingMode = .behindWindow
    /// The material used when `blending` asks for real sampling.
    var material: NSVisualEffectView.Material = .underWindowBackground
    var showsBorder: Bool = true
    /// The outline a surface draws. The three columns use a slightly stronger
    /// hairline than the shipped 6 % so the structure survives the thinner card.
    var borderColor: Color = SelectionStyle.stroke
    var body: some View {
        ZStack {
            GlassSurfaceRepresentable(
                cornerRadius: cornerRadius,
                style: style,
                interactive: interactive,
                tint: tint,
                plateAlpha: plateAlpha,
                usesImageMaterial: usesImageMaterial,
                backgroundStyle: backgroundStyle,
                blending: blending,
                material: material
            )

            if fillOpacity > 0 {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(GlassWash.fill(fillOpacity))
            }

            if showsBorder {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: 1)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        // A background must never swallow clicks meant for the content above it.
        .allowsHitTesting(false)
    }
}

/// SwiftUI wrapper around the AppKit backdrop. The AppKit side decides which
/// concrete view to install because only it knows whether it has a window.
struct GlassSurfaceRepresentable: NSViewRepresentable {
    var cornerRadius: CGFloat
    var style: GlassStyleKind
    var interactive: Bool
    var tint: Color?
    var plateAlpha: Double
    var usesImageMaterial: Bool
    var backgroundStyle: AppBackgroundStyle?
    var blending: NSVisualEffectView.BlendingMode = .behindWindow
    var material: NSVisualEffectView.Material = .underWindowBackground

    func makeNSView(context: Context) -> GlassSurfaceContainer {
        let view = GlassSurfaceContainer()
        view.configure(
            cornerRadius: cornerRadius,
            style: style,
            interactive: interactive,
            tint: tint,
            plateAlpha: plateAlpha,
            usesImageMaterial: usesImageMaterial,
            backgroundStyle: backgroundStyle,
            blending: blending,
            material: material
        )
        return view
    }

    func updateNSView(_ view: GlassSurfaceContainer, context: Context) {
        view.configure(
            cornerRadius: cornerRadius,
            style: style,
            interactive: interactive,
            tint: tint,
            plateAlpha: plateAlpha,
            usesImageMaterial: usesImageMaterial,
            backgroundStyle: backgroundStyle,
            blending: blending,
            material: material
        )
    }
}

/// Container that re-evaluates its backdrop when it gains or loses a window.
/// SwiftUI creates the representable before the window is attached, so the
/// first build is always the offscreen fallback; `viewDidMoveToWindow` then
/// swaps in the live glass.
@MainActor
final class GlassSurfaceContainer: NSView {
    private var backdrop: NSView?
    private var cornerRadius: CGFloat = 12
    private var style: GlassStyleKind = .regular
    private var interactive = false
    private var tint: NSColor?
    private var plateAlpha: Double = 0.20
    private var usesImageMaterial = false
    /// How the backdrop samples (see `GlassSurfaceFactory.makeBackdrop`), and
    /// with which material. `.behindWindow` is the desktop-sampling default
    /// every window-level surface uses; the pinned-image toolbar passes
    /// `.withinWindow` so the picture it floats over is what gets sampled.
    private var blending: NSVisualEffectView.BlendingMode = .behindWindow
    private var material: NSVisualEffectView.Material = .underWindowBackground
    /// When set, the surface stays on this background tier instead of
    /// following 外观 → 背景 (see `GlassSurface.backgroundStyle`).
    private var backgroundStyleOverride: AppBackgroundStyle?
    /// Runtime state the current backdrop was built for. `configure` compares
    /// these so changing 外观 → 背景 (or 主题风格) swaps the live backdrop
    /// instead of leaving a stale NSGlassEffectView under an opaque window.
    private var builtForTier: AppBackgroundStyle = .solid
    private var builtWithGlass = true

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        autoresizingMask = [.width, .height]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isOpaque: Bool { false }

    func configure(
        cornerRadius: CGFloat,
        style: GlassStyleKind,
        interactive: Bool,
        tint: Color?,
        plateAlpha: Double = 0.20,
        usesImageMaterial: Bool = false,
        backgroundStyle: AppBackgroundStyle? = nil,
        blending: NSVisualEffectView.BlendingMode = .behindWindow,
        material: NSVisualEffectView.Material = .underWindowBackground
    ) {
        let tintColor = tint.map { NSColor($0) }
        // A pinned tier ignores the global 外观 → 背景 while it is pinned, so
        // moving that setting must not rebuild this backdrop.
        let tier = usesImageMaterial ? .translucent : (backgroundStyle ?? AppearanceRuntime.backgroundStyle)
        let runtimeChanged = tier != builtForTier
            || AppearanceRuntime.useGlass != builtWithGlass
        let changed = cornerRadius != self.cornerRadius
            || style != self.style
            || interactive != self.interactive
            || plateAlpha != self.plateAlpha
            || usesImageMaterial != self.usesImageMaterial
            || backgroundStyle != self.backgroundStyleOverride
            || blending != self.blending
            || material != self.material
            || !Self.sameColor(tintColor, self.tint)
        self.cornerRadius = cornerRadius
        self.style = style
        self.interactive = interactive
        self.tint = tintColor
        self.plateAlpha = plateAlpha
        self.usesImageMaterial = usesImageMaterial
        self.blending = blending
        self.material = material
        self.backgroundStyleOverride = backgroundStyle
        if changed || runtimeChanged || backdrop == nil {
            builtForTier = tier
            builtWithGlass = AppearanceRuntime.useGlass
            rebuild()
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        rebuild()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        rebuild()
    }

    override func layout() {
        super.layout()
        backdrop?.frame = bounds
    }

    /// Test hook: the installed backdrop's concrete class.
    var backdropViewForTesting: NSView? { backdrop }

    private func rebuild() {
        let live = window != nil
        let new = GlassSurfaceFactory.makeBackdrop(
            cornerRadius: cornerRadius,
            style: style,
            interactive: interactive,
            tint: tint,
            plateAlpha: plateAlpha,
            offscreen: !live,
            appearance: effectiveAppearance,
            usesImageMaterial: usesImageMaterial,
            backgroundStyle: backgroundStyleOverride ?? AppearanceRuntime.backgroundStyle,
            blending: blending,
            material: material
        )
        let replaced = new !== backdrop
        if replaced {
            backdrop?.removeFromSuperview()
            new.frame = bounds
            new.autoresizingMask = [.width, .height]
            addSubview(new)
            backdrop = new
            needsLayout = true
        }
    }

    private static func sameColor(_ lhs: NSColor?, _ rhs: NSColor?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): true
        case let (lhs?, rhs?): lhs.isEqual(rhs)
        default: false
        }
    }
}

/// Builds the concrete backdrop. Pulled out of the container so the self test
/// can assert the class produced for each combination without a window server.
@MainActor
enum GlassSurfaceFactory {
    static let adaptiveCardColor = NSColor(name: nil) { appearance in
        opaqueCardColor(for: appearance)
    }

    /// Opaque card colour for 纯色 and offscreen renders. This is the old
    /// `floatingCard` tint (window background + 5 % label) baked into a single
    /// opaque colour, so the card keeps its shape without any transparency.
    nonisolated static func opaqueCardColor(for appearance: NSAppearance) -> NSColor {
        if LightAppearance.usesLight(appearance) { return LightAppearance.card }
        var resolved = NSColor.windowBackgroundColor
        appearance.performAsCurrentDrawingAppearance {
            let base = NSColor.windowBackgroundColor.usingColorSpace(.sRGB)
                ?? NSColor(srgbRed: 0.5, green: 0.5, blue: 0.5, alpha: 1)
            let label = NSColor.labelColor.usingColorSpace(.sRGB)
                ?? NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
            resolved = (base.blended(withFraction: 0.05, of: label) ?? base)
        }
        // The fallback must be genuinely opaque: `blended` can carry a 0.99
        // alpha from the system colours, which would make an offscreen card
        // slightly see-through.
        return resolved.withAlphaComponent(1)
    }

    static func makeBackdrop(
        cornerRadius: CGFloat,
        style: GlassStyleKind,
        interactive: Bool = false,
        tint: NSColor? = nil,
        plateAlpha: Double = 0.20,
        offscreen: Bool,
        appearance: NSAppearance = AppearanceRuntime.appearance,
        usesImageMaterial: Bool = false,
        backgroundStyle: AppBackgroundStyle = AppearanceRuntime.backgroundStyle,
        glassAllowed: Bool = AppearanceRuntime.useGlass,
        /// How the material samples. `.behindWindow` — the historical default
        /// for every window-level surface — blurs the desktop showing through
        /// the (non-opaque) window. `.withinWindow` blurs the content **inside
        /// this window**, which is the only correct mode for a plate that
        /// floats over in-window content: the pinned-image toolbar sits on a
        /// picture drawn in its own panel, so `.behindWindow` sampled the
        /// desktop behind the transparent panel and the picture never showed
        /// through.
        blending: NSVisualEffectView.BlendingMode = .behindWindow,
        /// Material used when sampling is on. `.underWindowBackground` is what
        /// the rest of the app's blur surfaces already install.
        material: NSVisualEffectView.Material = .underWindowBackground
    ) -> NSView {
        // 纯色 and offscreen: opaque card, never glass, never transparent.
        guard !offscreen, usesImageMaterial || backgroundStyle != .solid else {
            let card = GlassCardBackdropView()
            card.wantsLayer = true
            card.layer?.backgroundColor = opaqueCardColor(for: appearance).cgColor
            card.layer?.cornerRadius = cornerRadius
            card.layer?.cornerCurve = .continuous
            card.layer?.masksToBounds = true
            return card
        }

        if usesImageMaterial {
            // A blurred, lightly tinted panel. The blur is clipped to the same
            // continuous corner as the card, otherwise its square edges show up
            // as stray lines and bites at the corners.
            let container = NSView()
            container.wantsLayer = true
            container.layer?.cornerRadius = cornerRadius
            container.layer?.cornerCurve = .continuous
            container.layer?.masksToBounds = true
            let plate = liquidGlassTint(CGFloat(plateAlpha), for: appearance)
            // Only sample when the caller asked for in-window content. On a
            // window-level surface there is nothing of ours behind the plate
            // but the window's own glass, and every blur tried there reads as
            // fog on a card this small — that is why the shipped recipe is a
            // flat tint.
            guard blending == .withinWindow else {
                container.layer?.backgroundColor = plate.cgColor
                return container
            }
            // In-window content *does* need sampling: the pinned-image
            // toolbar floats on the pinned picture, and the picture has to be
            // visible under the plate, not the desktop behind the transparent
            // panel. The recipe is still the app's: the official glass (or, in
            // 经典, the same material the older systems use) samples, and the
            // exact same `liquidGlassTint` wash goes on top — one material,
            // one tint.
            var samplesWithGlass = false
            if #available(macOS 26.0, *), glassAllowed {
                let glass = NSGlassEffectView()
                // `.surface` is `.clear`: the app measured that a second
                // `.regular` stacked on the window's own glass reads as an
                // opaque slab, and over a picture the clear style is what lets
                // the picture through.
                glass.style = style.appKitStyle
                glass.cornerRadius = cornerRadius
                glass.wantsLayer = true
                glass.frame = container.bounds
                glass.autoresizingMask = [.width, .height]
                container.addSubview(glass)
                samplesWithGlass = true
            } else {
                let blur = VisualEffectBackdrop.makeBackdrop(material: material, blending: blending)
                blur.frame = container.bounds
                blur.autoresizingMask = [.width, .height]
                container.addSubview(blur)
            }
            let wash = NSView()
            wash.wantsLayer = true
            wash.layer?.backgroundColor = plate.cgColor
            wash.frame = container.bounds
            wash.autoresizingMask = [.width, .height]
            container.addSubview(wash)
            // A legibility floor for the *official glass* only. The pre-26
            // material is already semi-opaque and follows the appearance, so it
            // keeps `.primary` ink readable on its own (that is why the rest of
            // the app trusts it). The Liquid Glass style is far more
            // transmissive — measured on the pin toolbar at 2×, over a
            // near-black picture it left the plate at #56575a where black ink
            // is 2.9:1, so the plate uses a separate tint to support legibility.
            if samplesWithGlass {
                let floorView = NSView()
                floorView.wantsLayer = true
                let opacity = LightAppearance.usesLight(appearance) ? LightAppearance.imageToolbarFloor : GlassWash.plateFloor
                floorView.layer?.backgroundColor = liquidGlassTint(opacity, for: appearance).cgColor
                floorView.frame = container.bounds
                floorView.autoresizingMask = [.width, .height]
                container.addSubview(floorView)
            }
            return container
        }

        let container = NSView()
        container.wantsLayer = true
        container.layer?.cornerRadius = cornerRadius
        container.layer?.cornerCurve = .continuous
        container.layer?.masksToBounds = true
        let blur = VisualEffectBackdrop.makeBackdrop(material: material, blending: blending)
        blur.frame = container.bounds
        blur.autoresizingMask = [.width, .height]
        container.addSubview(blur)
        return container
    }
}

extension GlassSurfaceFactory {
    /// The plate tint every **small** glass surface shares: the 液态玻璃
    /// recipe's 20 % window-background wash. The toolbar's plate and the
    /// scrolling viewfinder's card read this one number, which is what keeps two
    /// surfaces in two different windows looking like the same material.
    static func liquidGlassTint(_ alpha: CGFloat = 0.20, for appearance: NSAppearance = AppearanceRuntime.appearance) -> NSColor {
        if LightAppearance.usesLight(appearance) { return LightAppearance.glass.withAlphaComponent(alpha) }
        var base = NSColor.windowBackgroundColor
        appearance.performAsCurrentDrawingAppearance {
            base = NSColor.windowBackgroundColor.usingColorSpace(.sRGB)
                ?? NSColor(srgbRed: 0.5, green: 0.5, blue: 0.5, alpha: 1)
        }
        return base.withAlphaComponent(alpha)
    }
}

/// The frosted desktop and the window paint are separate layers. The paint sits
/// above the AppKit material so desktop sampling cannot weaken its opacity.
struct AppBackground: View {
    let style: AppBackgroundStyle

    var body: some View {
        let opacity = style == .solid ? 1 : GlassOpacityRuntime.shared.windowOpacity
        ZStack {
            if opacity > 0 && opacity < 1 {
                // A restrained frost softens the desktop without washing out
                // the useful middle of the slider's range.
                VisualEffectBackdrop(strength: 0.32 * (1 - pow(1 - opacity, 4)))
            }
            WindowMaterialTint(style: style).opacity(opacity)
        }
        .background {
            BackdropShadow(isEnabled: style == .solid)
        }
        .allowsHitTesting(false)
    }
}

/// Applies the shadow preference to the window containing this backdrop.
private struct BackdropShadow: NSViewRepresentable {
    let isEnabled: Bool

    func makeNSView(context: Context) -> ShadowView {
        let view = ShadowView()
        view.showsShadow = isEnabled
        return view
    }

    func updateNSView(_ view: ShadowView, context: Context) {
        view.showsShadow = isEnabled
    }

    final class ShadowView: NSView {
        var showsShadow = true {
            didSet { updateShadow() }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            updateShadow()
        }

        private func updateShadow() {
            guard let window, window.hasShadow != showsShadow else { return }
            window.hasShadow = showsShadow
        }
    }
}

struct WindowMaterialTint: View {
    static let solidColor = NSColor(name: nil) { appearance in
        LightAppearance.usesLight(appearance) ? LightAppearance.solid : .windowBackgroundColor
    }
    private static let translucentColor = NSColor(name: nil) { appearance in
        LightAppearance.usesLight(appearance) ? LightAppearance.blurWash : .windowBackgroundColor
    }

    let style: AppBackgroundStyle

    var body: some View {
        Color(nsColor: style == .solid ? Self.solidColor : Self.translucentColor)
    }
}

/// Shows a simulated backdrop in settings without reading the user's desktop.
struct WindowMaterialSample: View {
    let style: AppBackgroundStyle

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            ZStack {
                if style == .translucent {
                    ZStack {
                        LinearGradient(colors: [Color(red: 0.51, green: 0.71, blue: 0.81),
                                                Color(red: 0.73, green: 0.67, blue: 0.78)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)
                        Ellipse()
                            .fill(Color(red: 0.90, green: 0.78, blue: 0.68))
                            .frame(width: size.width * 0.94, height: size.height * 0.93)
                            .offset(x: size.width * 0.32, y: size.height * 0.34)
                    }
                    .padding(-size.height * 0.20)
                    .blur(radius: size.height * 0.24)
                }
                WindowMaterialTint(style: style)
                    .opacity(style == .solid ? 1 : 0.64)
            }
            .clipped()
        }
    }
}

/// The one place selection and hover tints are defined. Neutral by design: a
/// solid accent fill is far too loud on top of a translucent surface.
enum SelectionStyle {
    static let cornerRadius: CGFloat = 7
    static let fillOpacity: Double = 0.12
    static let hoverOpacity: Double = 0.06
    static let hoverDuration: Double = 0.12

    static let fill = Color.primary.opacity(fillOpacity)
    static let hoverFill = Color.primary.opacity(hoverOpacity)
    static let stroke = Color.primary.opacity(0.06)
    static let hoverAnimation: Animation = .easeOut(duration: hoverDuration)

    static var resolvedFill: NSColor { .white.withAlphaComponent(fillOpacity) }
    static var resolvedHoverFill: NSColor { .white.withAlphaComponent(hoverOpacity) }

}

/// Ink for text that has to be read but must not compete with a row title.
///
/// `.tertiary` is a fixed 25 % alpha in both appearances. On the dark window
/// wash that measures ~2.2:1 — the group footers, the sidebar's section labels
/// and the status-menu rename placeholder were legible only if you already knew
/// what they said. 45 % is the first step that stays near 3.6:1 on both the
/// light and the dark ground while remaining clearly below `Color.secondary`
/// (which is the row-subtitle tier).
enum SupportingInk {
    static let text = Color(nsColor: NSColor(name: nil) { appearance in
        if LightAppearance.usesLight(appearance) { return NSColor.black.withAlphaComponent(0.64) }
        return NSColor.white.withAlphaComponent(0.45)
    })
}

/// The chip drawn behind a selected (or hovered) row.
struct SelectionBackground: View {
    var selected: Bool
    var hovered: Bool = false
    var cornerRadius: CGFloat = SelectionStyle.cornerRadius

    private var fill: Color {
        if selected { return SelectionStyle.fill }
        if hovered { return SelectionStyle.hoverFill }
        return .clear
    }

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(fill)
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(selected ? SelectionStyle.stroke : .clear, lineWidth: 1)
            }
    }
}

/// Per-section accents used by the navigation glyphs.
enum SectionPalette {
    static let history = Color.blue
    static let pins = Color.orange
    static let album = Color.pink
    static let capture = Color.purple
    static let settings = Color.secondary
}

/// Pointer feedback for a row: a wash fainter than selection, never stacked on
/// top of a selected row.
struct HoverHighlight: ViewModifier {
    var isSelected: Bool
    var isEnabled: Bool
    var cornerRadius: CGFloat
    var inset: EdgeInsets
    var forced: Bool?

    @State private var hovering = false

    private var active: Bool {
        // The forced seam is what the self test uses, so it must honour the
        // same `isEnabled` gate as real hover; otherwise a disabled row would
        // still light up under the test.
        if let forced { return forced && isEnabled && !isSelected }
        return hovering && isEnabled && !isSelected
    }

    func body(content: Content) -> some View {
        content
            .background {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(SelectionStyle.hoverFill)
                    .padding(inset)
                    .opacity(active ? 1 : 0)
                    .animation(SelectionStyle.hoverAnimation, value: active)
                    .allowsHitTesting(false)
            }
            .onContinuousHover { phase in
                switch phase {
                case .active: hovering = true
                case .ended: hovering = false
                }
            }
            .onDisappear { hovering = false }
    }
}

extension View {
    func hoverHighlight(
        isSelected: Bool = false,
        isEnabled: Bool = true,
        cornerRadius: CGFloat = SelectionStyle.cornerRadius,
        inset: EdgeInsets = EdgeInsets()
    ) -> some View {
        modifier(
            HoverHighlight(
                isSelected: isSelected,
                isEnabled: isEnabled,
                cornerRadius: cornerRadius,
                inset: inset,
                forced: nil
            )
        )
    }

    /// Test seam: pin the hover state without a real pointer.
    func hoverHighlightForTesting(
        _ active: Bool,
        isSelected: Bool = false,
        isEnabled: Bool = true
    ) -> some View {
        modifier(
            HoverHighlight(
                isSelected: isSelected,
                isEnabled: isEnabled,
                cornerRadius: SelectionStyle.cornerRadius,
                inset: EdgeInsets(),
                forced: active
            )
        )
    }
}

/// AppKit blur backdrop for SwiftUI; `behindWindow` is what actually reveals the
/// desktop, which is why the window is non-opaque on these styles.
struct VisualEffectBackdrop: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .underWindowBackground
    var blending: NSVisualEffectView.BlendingMode = .behindWindow
    var strength: Double = 1

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = Self.makeBackdrop(material: material, blending: blending)
        view.alphaValue = strength
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = material
        view.blendingMode = blending
        view.alphaValue = strength
    }

    static func makeBackdrop(
        material: NSVisualEffectView.Material = .underWindowBackground,
        blending: NSVisualEffectView.BlendingMode = .behindWindow
    ) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blending
        view.state = .active
        view.wantsLayer = true
        return view
    }
}

/// A plain layer-backed card: used for the opaque fallback and for panels that
/// must be a flat tint rather than a second material.
final class GlassCardBackdropView: NSView {}
