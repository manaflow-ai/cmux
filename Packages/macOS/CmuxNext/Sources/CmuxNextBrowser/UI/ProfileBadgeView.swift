public import AppKit
public import CmuxNextDesign
import CmuxNextIcons

/// How the browser toolbar's profile button shows a tab's browser profile: its
/// icon or first letter on its color (plans/cmux-next/data-model.md section 5).
public struct BrowserProfileBadge: Hashable, Sendable {
    public var monogram: String
    public var color: GroupColor?
    /// The profile's name, for the tooltip and VoiceOver.
    public var name: String
    /// An incognito tab's disc (cmuxterm-hq RFD 0125, D1: "incognito (dark disc, incognito glyph)"): the incognito
    /// glyph on the primary-text plate, never the plain person glyph; `monogram` and `color` are unused.
    public var isIncognito: Bool

    public init(monogram: String, color: GroupColor?, name: String, isIncognito: Bool = false) {
        self.monogram = monogram
        self.color = color
        self.name = name
        self.isIncognito = isIncognito
    }

    /// An incognito tab's disc, named `name` (the window's "Incognito").
    public static func incognito(name: String) -> BrowserProfileBadge {
        BrowserProfileBadge(monogram: "", color: nil, name: name, isIncognito: true)
    }

    /// The disc's fill and its glyph's ink: the profile's color under the secondary text, or for incognito the primary
    /// text's plate under the ink drawn on it (dark on a light theme, as Chrome's incognito avatar; light on a dark one,
    /// where a dark disc would vanish into the bar). Read inside the theme being drawn.
    @MainActor var plate: NSColor { isIncognito ? Palette.textPrimary : color?.fill ?? Palette.hoverFill }
}

extension BrowserProfileBadge {
    /// The avatar rendered at `@2x` in `scope`'s theme: crisp colored or neutral disc with optically centered
    /// initial/symbol/emoji (or the incognito glyph on a primary-ink disc), never depending on ambient draw-time
    /// appearance.
    @MainActor public func avatarImage(side: CGFloat, scope: ThemeScope = .app) -> NSImage {
        let size = NSSize(width: side, height: side)
        let image = NSImage(size: size)
        image.isTemplate = false
        let pixels = max(1, Int((side * 2).rounded()))
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else { return image }
        rep.size = size
        guard let context = NSGraphicsContext(bitmapImageRep: rep) else { return image }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        scope.perform {
            drawAvatar(in: NSRect(origin: .zero, size: size))
        }
        NSGraphicsContext.restoreGraphicsState()
        image.addRepresentation(rep)
        return image
    }

    /// theme-scoped: called inside `scope.perform` when rendering ``avatarImage(side:scope:)``.
    @MainActor private func drawAvatar(in rect: NSRect) {
        let ctx = NSGraphicsContext.current?.cgContext
        if isIncognito {
            if let ctx {
                ctx.setFillColor(Palette.textPrimary.cgColor)
                ctx.fillEllipse(in: rect)
            }
            let glyphSize = max(9, (rect.height * 0.64).rounded())
            // chrome-icons: allow the incognito disc wears the window's own incognito mark (IncognitoBadgeView); Chromium's pin has none
            let glyph = NSImage.icon(.browserIncognito, size: glyphSize)
            let inked = Self.inked(glyph, Palette.textOnPrimary)
            let box = inked.size
            inked.draw(in: NSRect(x: rect.midX - box.width / 2, y: rect.midY - box.height / 2, width: box.width, height: box.height))
            return
        }

        if case .emoji(let emoji) = IconValue(wire: monogram) {
            if let color {
                let fill = color.chipFill
                if let ctx {
                    ctx.setFillColor(fill.cgColor)
                    ctx.fillEllipse(in: rect)
                }
                drawRim(in: rect, alpha: 0.14)
                let font = NSFont.systemFont(ofSize: max(8, (rect.height * 0.62).rounded()))
                let text = NSAttributedString(string: emoji, attributes: [.font: font])
                let box = text.size()
                text.draw(at: NSPoint(x: rect.midX - box.width / 2, y: rect.midY - box.height / 2))
            } else {
                let font = NSFont.systemFont(ofSize: max(9, (rect.height * 0.82).rounded()))
                let text = NSAttributedString(string: emoji, attributes: [.font: font])
                let box = text.size()
                text.draw(at: NSPoint(x: rect.midX - box.width / 2, y: rect.midY - box.height / 2))
            }
            return
        }

        let fill: NSColor
        let ink: NSColor
        if let color {
            fill = color.chipFill
            ink = OmnibarStyle.ink.iconColor(on: [fill], bare: false)
        } else {
            fill = Palette.textPrimary.withAlphaComponent(0.12)
            ink = Palette.textPrimary
        }
        if let ctx {
            ctx.setFillColor(fill.cgColor)
            ctx.fillEllipse(in: rect)
        }
        drawRim(in: rect, alpha: color == nil ? 0.16 : 0.14)

        if let symbol = ProfileBadgeView.symbolImage(monogram) {
            let pointSize = max(8, (rect.height * 0.52).rounded())
            let configured = symbol.withSymbolConfiguration(
                NSImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold).applying(.init(paletteColors: [ink]))
            ) ?? symbol
            let box = configured.size
            configured.draw(in: NSRect(x: rect.midX - box.width / 2, y: rect.midY - box.height / 2, width: box.width, height: box.height))
            return
        }

        let letter: String = if monogram.count != 1 {
            name.first.map { String($0).uppercased() } ?? "?"
        } else {
            monogram
        }
        let font = NSFont.systemFont(ofSize: max(8, (rect.height * 0.56).rounded()), weight: .semibold)
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: ink]
        let bounds = (letter as NSString).boundingRect(
            with: .zero, options: [.usesLineFragmentOrigin, .usesDeviceMetrics], attributes: attributes
        )
        let x = rect.midX - bounds.midX
        let baseline = rect.midY - font.capHeight / 2
        let y = baseline + font.descender
        (letter as NSString).draw(at: NSPoint(x: x, y: y), withAttributes: attributes)
    }

    /// theme-scoped: called inside `scope.perform` when rendering ``drawAvatar(in:)``.
    @MainActor private func drawRim(in rect: NSRect, alpha: CGFloat) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let width: CGFloat = 0.5
        ctx.setStrokeColor(Palette.textPrimary.withAlphaComponent(alpha).cgColor)
        ctx.setLineWidth(width)
        ctx.strokeEllipse(in: rect.insetBy(dx: width / 2, dy: width / 2))
    }

    /// Template `image` filled with `ink` (the pack's icons are templates, which a drawing handler does not tint).
    nonisolated static func inked(_ image: NSImage, _ ink: NSColor) -> NSImage {
        NSImage(size: image.size, flipped: false) { rect in
            image.draw(in: rect)
            ink.set()
            rect.fill(using: .sourceAtop)
            return true
        }
    }

    nonisolated static func letterSize(side: CGFloat, least: CGFloat) -> CGFloat { max(least, (side * 0.42).rounded()) }
}

extension BrowserProfileBadge {
    /// The avatar of `record`, as the toolbar button draws it.
    public init(_ record: BrowserProfileRecord) {
        self.init(monogram: record.monogram, color: record.color.flatMap(GroupColor.init(rawValue:)), name: record.name)
    }

    /// Each profile's menu avatar by its id, sized to ``MenuMetrics/iconSize`` so it lands 1:1 on the glass menu grid.
    @MainActor public static func menuImages(_ records: [BrowserProfileRecord], scope: ThemeScope = .app) -> [String: NSImage] {
        Dictionary(
            records.map { ($0.id, BrowserProfileBadge($0).avatarImage(side: MenuMetrics.iconSize, scope: scope)) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    /// The profile menu's header row for a tab with this profile: its name, why the tab has it (`source`; for an
    /// incognito tab, when its data goes) and its menu-grid avatar.
    @MainActor public func menuHeader(_ source: BrowserProfileCascade.Source, scope: ThemeScope = .app) -> (title: String, subtitle: String?, image: NSImage?) {
        (name, isIncognito ? BrowserProfileStrings.incognitoReason : BrowserProfileStrings.reason(source), avatarImage(side: MenuMetrics.iconSize, scope: scope))
    }
}

/// The round avatar the toolbar's profile button draws in place of its glyph: the tab's
/// browser profile, at the toolbar's right, outside the address bar (Leo 2026-11-22, "move it
/// outside the omnibar"). It only draws: the button under it takes the press, the tooltip and
/// the accessibility label.
final class ProfileBadgeView: NSView {
    /// The disc's side beside toolbar glyphs whose box is `glyph` wide: 4 pt past their ink (a filled
    /// disc reads smaller than a glyph of the same side), 20 pt at Standard; never past `limit`.
    static func side(forGlyph glyph: CGFloat, limit: CGFloat) -> CGFloat {
        min((glyph * DensityTokens.toolbarGlyphInkRatio + 4).rounded(), limit)
    }
    private(set) var side: CGFloat
    private lazy var widthConstraint = widthAnchor.constraint(equalToConstant: side)
    private lazy var heightConstraint = heightAnchor.constraint(equalToConstant: side)
    private let label = ChromeLabel(labelWithString: "")
    private let symbol = NSImageView()
    /// What the badge shows now (tests): an SF Symbol name, or text.
    private(set) var shownSymbol: String?
    var shownText: String { label.stringValue }
    private var color: GroupColor?
    /// The profile shown now.
    private(set) var badge: BrowserProfileBadge?
    private static let maxCachedSymbols = 32
    struct PaintState: Equatable {
        let plateColor: CGColor
        let inkColor: CGColor
    }

    private(set) var appliedPaintState: PaintState?
    private var cachedSymbols: [String: NSImage] = [:]
    private var cachedIncognitoImage: (size: CGFloat, image: NSImage)?
    var resolveSymbol: @MainActor (String) -> NSImage? = ProfileBadgeView.symbolImage
    var resolveIncognito: @MainActor (CGFloat) -> NSImage = { size in
        NSImage.icon(.browserIncognito, size: size) // chrome-icons: allow the window's incognito mark, as above
    }

    init(side: CGFloat) {
        self.side = side
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = side / 2
        translatesAutoresizingMaskIntoConstraints = false
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = .systemFont(ofSize: TypeScale.caption, weight: .semibold)
        label.alignment = .center
        symbol.translatesAutoresizingMaskIntoConstraints = false
        symbol.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: TypeScale.caption, weight: .semibold)
        symbol.isHidden = true
        addSubview(label)
        addSubview(symbol)
        NSLayoutConstraint.activate([
            symbol.centerXAnchor.constraint(equalTo: centerXAnchor),
            symbol.centerYAnchor.constraint(equalTo: centerYAnchor),
            widthConstraint,
            heightConstraint,
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setAccessibilityElement(false)
    }

    /// Another density or screen: the disc follows the toolbar's glyph size.
    func setSide(_ next: CGFloat) {
        guard next != side else { return }
        side = next
        widthConstraint.constant = next
        heightConstraint.constant = next
        layer?.cornerRadius = next / 2
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The press belongs to the button under the disc.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(_ badge: BrowserProfileBadge) {
        self.badge = badge
        color = badge.color
        var contentChanged = false
        if badge.isIncognito {
            let nextSymbol = IconName.browserIncognito.rawValue
            if shownSymbol != nextSymbol { shownSymbol = nextSymbol; contentChanged = true }
            let image = cachedIncognito(size: TypeScale.caption + 2)
            if symbol.image !== image { symbol.image = image; contentChanged = true }
            if !label.stringValue.isEmpty { label.stringValue = ""; contentChanged = true }
        } else if let image = cachedSymbol(named: badge.monogram) {
            // A profile icon is an emoji, a letter, or an SF Symbol name.
            if shownSymbol != badge.monogram { shownSymbol = badge.monogram; contentChanged = true }
            if symbol.image !== image { symbol.image = image; contentChanged = true }
            if !label.stringValue.isEmpty { label.stringValue = ""; contentChanged = true }
        } else {
            if shownSymbol != nil { shownSymbol = nil; contentChanged = true }
            if symbol.image != nil { symbol.image = nil; contentChanged = true }
            if label.stringValue != badge.monogram { label.stringValue = badge.monogram; contentChanged = true }
        }
        let hideSymbol = shownSymbol == nil
        if symbol.isHidden != hideSymbol { symbol.isHidden = hideSymbol; contentChanged = true }
        let paintChanged = applyPaintState()
        if contentChanged || paintChanged { needsDisplay = true }
    }

    private func cachedIncognito(size: CGFloat) -> NSImage {
        if let cached = cachedIncognitoImage, cached.size == size { return cached.image }
        let image = resolveIncognito(size)
        cachedIncognitoImage = (size, image)
        return image
    }

    private func cachedSymbol(named name: String) -> NSImage? {
        guard Self.isSymbolName(name) else { return nil }
        if let cached = cachedSymbols[name] { return cached }
        guard let image = resolveSymbol(name) else { return nil }
        if cachedSymbols.count >= Self.maxCachedSymbols { cachedSymbols.removeAll(keepingCapacity: true) }
        cachedSymbols[name] = image
        return image
    }

    static func isSymbolName(_ name: String) -> Bool {
        name.count > 1 && name.allSatisfy { ($0.isASCII && ($0.isLowercase || $0.isNumber)) || $0 == "." }
    }

    /// The symbol for `name` when it is an SF Symbol name (lowercase
    /// letters, digits and dots, more than one character).
    static func symbolImage(_ name: String) -> NSImage? {
        guard isSymbolName(name) else { return nil }
        // chrome-icons: allow the profile's own symbol, chosen by the user
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)
    }

    nonisolated override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        _ = applyPaintState()
    }

    @discardableResult
    private func applyPaintState() -> Bool {
        performWithTheme {
            let newTab = isInNewTabRow
            let isDefaultNeutral = badge?.isIncognito != true && color == nil
            let plate: NSColor = if isDefaultNeutral && newTab {
                OmnibarStyle.newTabProfilePlate
            } else {
                badge?.plate ?? color?.fill ?? Palette.hoverFill
            }
            let plateCG = plate.cgColor
            // The bar's ink on this plate over every ground the bar shows (`OmnibarInk`), not the theme's secondary
            // text, which a color plate or the bar's lift could take under 4.5:1 (issue 50986). Incognito's plate is
            // the primary text, so its glyph takes the ink made for that plate.
            let ink: NSColor = if badge?.isIncognito == true {
                Palette.textOnPrimary
            } else if isDefaultNeutral {
                newTab ? OmnibarStyle.newTabMutedInk : OmnibarStyle.inBarIconInk(for: self)
            } else {
                OmnibarStyle.ink.iconColor(on: [plate], bare: false)
            }
            let inkCG = ink.cgColor
            let nextState = PaintState(plateColor: plateCG, inkColor: inkCG)
            if appliedPaintState == nextState, layer?.backgroundColor == plateCG {
                return false
            }
            if layer?.backgroundColor != plateCG { layer?.backgroundColor = plateCG }
            label.textColor = ink
            symbol.contentTintColor = ink
            appliedPaintState = nextState
            return true
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyPaintState()
    }

    /// A theme repaint skips a badge outside a window: entering one redraws it in the shown theme's ink.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { needsDisplay = true }
    }

    /// The label's color now (tests).
    var shownTextColor: NSColor? { label.textColor }
}
