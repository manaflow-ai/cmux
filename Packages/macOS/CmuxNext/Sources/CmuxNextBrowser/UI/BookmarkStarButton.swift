public import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// Whether the omnibar shows the bookmark star, and filled or hollow
/// (plans/cmux-next/bookmarks.md section 3).
public enum BookmarkStarState: Hashable, Sendable {
    /// No star: a page that cannot be bookmarked (blank, internal) or no host wiring.
    case hidden
    /// Hollow: the page is not bookmarked.
    case off
    /// Filled: the page is bookmarked in this tab's browser profile.
    case on
}

/// The star at the trailing end of the omnibar. Click (or Space/Return when
/// it has the keyboard) asks the host to bookmark the page or edit its
/// bookmark; the host anchors the edit bubble at this view.
final class BookmarkStarButton: NSView, PointerHoverReporting {
    /// The star, its ink in the middle of the plate on whole pixels (`InkCenteredGlyphView`).
    private let image = InkCenteredGlyphView()
    /// Where the pointer is now (`OmnibarPointer`).
    private var hover: PointerHover?
    private var isHovered: Bool { hover?.isHovering ?? false }
    var isPointerHovering: Bool { isHovered }
    var onPress: ((NSView) -> Void)?

    var state: BookmarkStarState = .hidden {
        didSet {
            guard state != oldValue else { return }
            applyImage()
            let label = state == .on ? Strings.bookmarkEdit : Strings.bookmarkAdd
            setAccessibilityLabel(label)
            needsDisplay = true
        }
    }

    private struct ColorKey: Equatable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        @MainActor
        init?(_ color: NSColor, in appearance: NSAppearance) {
            var resolved: NSColor?
            appearance.performAsCurrentDrawingAppearance {
                resolved = color.usingColorSpace(.extendedSRGB)
            }
            guard let resolved else { return nil }
            red = resolved.redComponent
            green = resolved.greenComponent
            blue = resolved.blueComponent
            alpha = resolved.alphaComponent
        }
    }

    private struct GlyphKey: Hashable {
        let active: Bool
        let size: CGFloat
    }

    private struct TintKey: Equatable {
        let color: ColorKey
        let scale: CGFloat
    }

    private static let glyphCacheLimit = 4
    /// Re-applies the star's size when the density or `browser.omnibar.*` sizes change.
    private let density = DensityBinding()
    private var cachedGlyphs: [GlyphKey: NSImage] = [:]
    private var appliedGlyphKey: GlyphKey?
    private var appliedTintKey: TintKey?
    var resolveGlyph: @MainActor (Bool, CGFloat) -> NSImage = { active, size in
        NSImage.icon(active ? .browserOmniboxStarActive : .browserOmniboxStar, size: size)
    }
    var onApplyTint: (@MainActor () -> Void)?

    /// The star draws at `OmnibarStyle.starIconSize`, its ink centered on the plate on whole pixels (`InkCenteredGlyphView`).
    private func applyImage(size: CGFloat = OmnibarStyle.starIconSize) {
        let key = GlyphKey(active: state == .on, size: size)
        if appliedGlyphKey == key, image.glyph != nil { return }
        let glyph: NSImage
        if let cached = cachedGlyphs[key] {
            glyph = cached
        } else {
            if cachedGlyphs.count >= Self.glyphCacheLimit {
                cachedGlyphs.removeAll(keepingCapacity: true)
            }
            glyph = resolveGlyph(key.active, key.size)
            cachedGlyphs[key] = glyph
        }
        image.glyph = glyph
        appliedGlyphKey = key
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = OmnibarStyle.starPlateCornerRadius(side: OmnibarStyle.starPlateSize)
        // Helium's plate has circular corners.
        layer?.cornerCurve = .circular
        translatesAutoresizingMaskIntoConstraints = false
        image.autoresizingMask = [.width, .height]
        addSubview(image)
        NSLayoutConstraint.activate([
            // Helium's plate: the bar's height less its edge inset on each side, 24 pt at Compact.
            density.bind(widthAnchor.constraint(equalToConstant: 0)) { OmnibarStyle.starPlateSize },
            density.bind(heightAnchor.constraint(equalToConstant: 0)) { OmnibarStyle.starPlateSize },
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityIdentifier("cmux.browser.bookmarkStar")
        hover = PointerHover(self) { [weak self] _ in self?.paintFill(animated: true) }
        density.update { [weak self] in
            guard let self else { return }
            // Read the size even while hidden, so the loop keeps following it.
            let size = OmnibarStyle.starIconSize
            if state != .hidden { applyImage(size: size) }
            needsDisplay = true
        }
        density.start()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layout() {
        super.layout()
        // The bar's height can change live (density, `browser.omnibar.height`): the corner follows it.
        let radius = OmnibarStyle.starPlateCornerRadius(side: min(bounds.width, bounds.height))
        if layer?.cornerRadius != radius { layer?.cornerRadius = radius }
        if image.frame != bounds { image.frame = bounds }
    }

    /// The badge takes the whole press (not its image or label) and the first
    /// one in a browser window that is not key: one click acts, as Chrome's
    /// omnibar buttons do (user, 2026-10-28, "click the star twice").
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func accessibilityPerformPress() -> Bool {
        onPress?(self)
        return true
    }

    override func mouseDown(with event: NSEvent) {
        onPress?(self)
    }

    /// The star registers no cursor rect of its own: the bar's arrow shows over it
    /// (`OmnibarPointer`), as over every clickable control.
    override func resetCursorRects() {}

    /// The rects `resetCursorRects` registered, while non-nil (tests).
    var recordedCursorRects: [(rect: NSRect, cursor: NSCursor)]?

    override func addCursorRect(_ rect: NSRect, cursor object: NSCursor) {
        recordedCursorRects?.append((rect, object))
        super.addCursorRect(rect, cursor: object)
    }

    override func viewDidHide() {
        super.viewDidHide()
        hover?.refresh()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        hover?.refresh()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        hover?.refresh()
        // A theme repaint reaches only views in a window: one meanwhile left the star the old theme's ink, and only
        // a click (a state change) redrew it (https://github.com/manaflow-ai/cmux/issues/50986).
        if window != nil { needsDisplay = true }
    }

    /// The star's tint now (tests).
    var shownTint: NSColor? { image.contentTintColor }

    nonisolated override var wantsUpdateLayer: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func updateLayer() {
        // A redraw during a hover fade leaves the fade running.
        if layer?.animation(forKey: "backgroundColor") == nil { paintFill(animated: false) }
        performWithTheme {
            // One ink, hollow or filled: the shape says bookmarked, not the color. The hollow star drew the secondary
            // tone and the filled one the primary, so a click turned a dim star white (issue 50986).
            let tint = state == .on ? OmnibarStyle.iconInk : OmnibarStyle.inBarIconInk(for: self)
            let scale = window?.backingScaleFactor ?? 2
            let tintKey = ColorKey(tint, in: effectiveAppearance).map { TintKey(color: $0, scale: scale) }
            if tintKey == nil || appliedTintKey != tintKey {
                image.contentTintColor = tint
                appliedTintKey = tintKey
                onApplyTint?()
            }
        }
    }

    /// The hover fill eases in and clears at once (`ChromeHover.fade`).
    private func paintFill(animated: Bool) {
        guard let layer else { return }
        performWithTheme {
            ChromeHover.paint(layer, isHovered ? OmnibarStyle.starHoverFill(isDark: themeScope.tokens.isDark) : nil, animated: animated && window != nil)
        }
    }
}
