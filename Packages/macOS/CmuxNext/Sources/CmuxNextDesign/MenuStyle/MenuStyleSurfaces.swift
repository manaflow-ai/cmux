public import AppKit
import CmuxNextCompat
import CmuxNextDesignTokens

/// Every menu card made by ``Glass/makeMenuPanel(content:cornerRadius:interactive:)`` that is still
/// alive, held weakly, so a style change (``DesignSettings/menuStyle``) restyles a popover that stays
/// made between opens (page info, extensions, the Chief card) as well as the next menu that opens.
@MainActor
public final class MenuStyleSurfaces {
    private final class Entry {
        weak var surface: OverlaySurfaceView?
        let baseRadius: CGFloat
        init(_ surface: OverlaySurfaceView, baseRadius: CGFloat) {
            self.surface = surface
            self.baseRadius = baseRadius
        }
    }

    private var entries: [Entry] = []
    /// The style the menus made inside ``MenuStyle/rendering(_:_:)`` take (the gallery's cards).
    var renderOverride: MenuStyle?
    /// The text box the gallery's cards are made with (``MenuHeaderField/active``); nil: the Debug choice.
    var headerFieldOverride: MenuHeaderField?
    /// The Debug gallery, made on its first show.
    private var gallery: MenuStyleGallery?
    /// Follows the Debug choices (`menus.style`, `menus.gallery`, `menus.galleryAppearance`): a style change
    /// restyles every live card; a gallery choice shows or closes the gallery.
    private var watch: Task<Void, Never>?

    public init() {
        watch = Task { [weak self] in
            var last = Watched.now()
            for await now in ObservationStream({ Watched.now() }) where now != last {
                if now.style != last.style { self?.restyleAll() }
                if now.sample != last.sample || now.appearance != last.appearance || now.compare != last.compare
                    || (now.field != last.field && now.compare != .styles) {
                    self?.showGallery(now.sample, appearance: now.appearance, compare: now.compare)
                }
                if now.demo != last.demo, now.demo != .off { self?.gallery?.play(now.demo) }
                last = now
            }
        }
    }

    /// The Debug choices the surfaces follow.
    private nonisolated struct Watched: Equatable, Sendable {
        var style: MenuStyle, sample: MenuStyleGallerySample, appearance: MenuStyleGalleryAppearance
        var compare: MenuStyleGalleryCompare, demo: MenuStyleGalleryDemo, field: MenuHeaderField

        @MainActor static func now() -> Watched {
            Watched(style: MenuStyle.tunable.value, sample: MenuStyle.galleryTunable.value,
                    appearance: MenuStyle.galleryAppearanceTunable.value, compare: MenuStyle.galleryCompareTunable.value,
                    demo: MenuStyle.galleryDemoTunable.value, field: MenuHeaderField.tunable.value)
        }
    }

    /// The gallery on `sample` in `appearance`, comparing `compare`; ``MenuStyleGallerySample/off`` closes it.
    public func showGallery(_ sample: MenuStyleGallerySample, appearance: MenuStyleGalleryAppearance = .system,
                            compare: MenuStyleGalleryCompare = .styles) {
        guard sample != .off else {
            gallery?.close()
            return
        }
        let gallery = self.gallery ?? MenuStyleGallery()
        self.gallery = gallery
        gallery.show(sample: sample, appearance: appearance, compare: compare)
    }

    /// Styles `surface` in the active style now and again on every later change. A card made inside
    /// ``MenuStyle/rendering(_:_:)`` (the gallery) keeps that style and never follows a change.
    func register(_ surface: OverlaySurfaceView, baseRadius: CGFloat) {
        let spec = MenuStyle.active.spec
        if renderOverride == nil {
            entries.removeAll { $0.surface == nil }
            entries.append(Entry(surface, baseRadius: baseRadius))
        }
        Self.apply(spec, to: surface, baseRadius: baseRadius)
    }

    /// How many live menu cards the style reaches (tests and `debug.menu_style`).
    public var liveCount: Int {
        entries.removeAll { $0.surface == nil }
        return entries.count
    }

    /// Restyles every live card in the active style.
    public func restyleAll() {
        entries.removeAll { $0.surface == nil }
        let spec = MenuStyle.active.spec
        for entry in entries {
            guard let surface = entry.surface else { continue }
            Self.apply(spec, to: surface, baseRadius: entry.baseRadius)
        }
    }

    /// `spec`'s material, corner, fill and edge on `surface` (a card of `baseRadius` under ``MenuStyle/current``).
    public static func apply(_ spec: MenuStyleSpec, to surface: OverlaySurfaceView, baseRadius: CGFloat) {
        let radius = spec.cornerRadius ?? baseRadius
        surface.cornerRadius = radius
        switch spec.material {
        case .current: surface.materialOverride = nil
        case .systemGlass, .tintedGlass: surface.materialOverride = Glass.isLiquidGlassAvailable ? .liquidGlass : .vibrancy
        case .menuMaterial: surface.materialOverride = .vibrancy
        case .solid: surface.materialOverride = .opaque
        }
        let fill = surface.contentView.subviews.compactMap { $0 as? MenuStyleFillView }.first ?? {
            let view = MenuStyleFillView(frame: surface.contentView.bounds)
            view.autoresizingMask = [.width, .height]
            surface.contentView.addSubview(view, positioned: .below, relativeTo: nil)
            return view
        }()
        // The system menu material (or, before macOS 26, a glass style's stand-in), sampled behind the
        // window; back to the card's own material under Current.
        if let effect = surface.subviews.compactMap({ $0 as? NSVisualEffectView }).first {
            if fill.originalMaterial == nil { fill.originalMaterial = (effect.material, effect.blendingMode) }
            switch spec.material {
            case .current:
                if let (material, blending) = fill.originalMaterial {
                    effect.material = material
                    effect.blendingMode = blending
                }
            default:
                effect.material = .menu
                effect.blendingMode = .behindWindow
            }
        }
        if let host = surface.window?.contentView as? PopupHostView {
            host.cornerRadius = radius
        }
        fill.update(spec, cornerRadius: radius)
        surface.contentView.subviews.compactMap { $0 as? GlassMenuVeilView }.forEach { $0.needsDisplay = true }
    }

    /// The share of today's veil the style lays on its glass (``GlassMenuVeilView``).
    public static func veilScale(_ spec: MenuStyleSpec) -> CGFloat {
        switch spec.material {
        case .current: 1
        case .systemGlass(let veil): veil
        case .tintedGlass(_, let veil): veil
        case .menuMaterial, .solid: 0
        }
    }
}

/// A style's own layer on a menu card, under its rows: the accent of a tinted glass and the card's edge
/// (``MenuStyleSpec/borderOpacity``). Draws nothing under ``MenuStyle/current``. It never takes a click.
@MainActor
final class MenuStyleFillView: NSView {
    /// The style this card shows (its veil reads it, ``GlassMenuVeilView``).
    private(set) var spec = MenuStyleSpec()
    /// The card's own effect material and blending, put back under ``MenuStyle/current``.
    var originalMaterial: (NSVisualEffectView.Material, NSVisualEffectView.BlendingMode)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var wantsUpdateLayer: Bool { true }

    func update(_ spec: MenuStyleSpec, cornerRadius: CGFloat) {
        self.spec = spec
        layer?.cornerRadius = cornerRadius
        layer?.cornerCurve = .continuous
        needsDisplay = true
    }

    override func updateLayer() {
        performWithTheme {
            if case .tintedGlass(let accent, _) = spec.material {
                layer?.backgroundColor = Palette.accentFill.withAlphaComponent(accent).cgColor
            } else {
                layer?.backgroundColor = NSColor.clear.cgColor
            }
            if let opacity = spec.borderOpacity, Borders.drawsLines {
                layer?.borderWidth = spec.borderWidth
                layer?.borderColor = Palette.textPrimary.withAlphaComponent(opacity).cgColor
            } else {
                layer?.borderWidth = 0
            }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        needsDisplay = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
