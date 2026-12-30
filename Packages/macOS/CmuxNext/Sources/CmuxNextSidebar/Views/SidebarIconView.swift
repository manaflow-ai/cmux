import AppKit
import CmuxNextIcons
import CmuxNextDesign
import QuartzCore

/// Workspace icon: the user's choice, an SF Symbol (tinted with the
/// workspace color), one emoji (on a chip of the workspace color) or a color
/// alone shown as a small dot; a browser workspace's page icon, untinted;
/// else nothing. It has no kind glyph or agent brand fallback: workspace rows
/// are text only by default (WORKSPACE-ROWS-NO-DEFAULT-ICON, Lawrence 2026-10-14).
final class SidebarIconView: NSView {
    private struct ColorKey: Equatable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        init?(_ color: NSColor) {
            guard let resolved = color.usingColorSpace(.extendedSRGB) else { return nil }
            red = resolved.redComponent
            green = resolved.greenComponent
            blue = resolved.blueComponent
            alpha = resolved.alphaComponent
        }
    }

    private struct LayerKey: Equatable {
        let icon: WorkspaceIcon?
        let tint: ColorKey?
        let swatchHidden: Bool
        let swatchColor: ColorKey?
        let scale: CGFloat
    }

    private struct LayoutKey: Equatable {
        let size: CGSize
        let icon: WorkspaceIcon?
        let leadsWithInk: Bool
        let inkKey: String
        let glyphSide: CGFloat
        let dotSize: CGFloat
        let rowGlyphOpticalSide: CGFloat
        let rowFaviconOpticalSide: CGFloat
        let faviconTreatment: SidebarFaviconTreatment?
        let scale: CGFloat
    }

    private let imageView = DecorativeImageView()
    private let swatch = CALayer()
    private let emoji = SidebarEmojiGlyphView()
    /// The shown favicons' measured ink and drawn bitmaps (the one favicon path, `SidebarFaviconRenditions`).
    private let renditions = SidebarFaviconRenditions()
    private var icon: WorkspaceIcon?
    /// What the last `configure` drew from (the glyphs scale with the title font and the density's icon column; a favicon follows the favicon style).
    private var configured: (icon: WorkspaceIcon?, pointSize: CGFloat, faviconStyle: SidebarFaviconStyle)?
    /// How the shown favicon draws and the pixel side its bitmap was made at; nil without a favicon. Drawn again
    /// when the theme, the backing scale or the style changes, never per frame.
    private var faviconDrawing: SidebarFaviconDrawing?
    private var appliedLayerKey: LayerKey?
    private var appliedLayoutKey: LayoutKey?
    var onUpdateLayer: (@MainActor () -> Void)?
    var onLayoutPass: (@MainActor () -> Void)?
    /// One ink for every symbol, tinted or not (the solid group header's
    /// glyph ink, cx-qno.22: a red icon must not vanish on a red bar); nil
    /// keeps a symbol's tint and draws an uncolored one in the secondary text color.
    var symbolInk: NSColor? { didSet { if symbolInk != oldValue { needsDisplay = true } } }

    /// Start the glyph's ink (an emoji, a symbol, a favicon, a dot, or an emoji's chip) at the view's leading edge
    /// instead of centering it: a workspace row's icon column, whose box starts at the row inset (Lawrence msg 19643,
    /// `SidebarStyle.iconColumnGlyphX`). Group and section headers keep the glyph centered.
    var leadsWithInk = false {
        didSet {
            guard leadsWithInk != oldValue else { return }
            needsLayout = true
        }
    }
    /// The cache key of the shown image's ink (`SidebarGlyphInk`): the symbol and size, or the favicon image.
    private var inkKey = ""

    /// Rows reserve room only for a chosen icon or a page's favicon.
    static func showsIcon(_ icon: WorkspaceIcon?) -> Bool { icon != nil }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        swatch.actions = [
            "bounds": NSNull(), "position": NSNull(), "frame": NSNull(),
            "backgroundColor": NSNull(), "cornerRadius": NSNull(), "cornerCurve": NSNull(), "hidden": NSNull(),
        ]
        swatch.cornerCurve = .continuous
        layer?.addSublayer(swatch)
        // The optical size can draw an image with a transparent margin larger than its square (`SidebarOpticalGlyph`).
        imageView.imageScaling = .scaleProportionallyUpOrDown
        addSubview(imageView)
        addSubview(emoji)
        // Decorative: the row it sits in names the workspace, group or machine.
        setAccessibilityElement(false)
        emoji.setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    nonisolated override var wantsUpdateLayer: Bool { true }

    /// The chip behind a colored emoji: the color, light enough that the emoji reads.
    static let chipAlpha: CGFloat = 0.35

    /// Whether the emoji sits on a color chip (tests).
    var showsChip: Bool {
        if case .emoji(_, _?)? = icon { !swatch.isHidden } else { false }
    }

    func configure(icon: WorkspaceIcon?) {
        // A row's status tick configures the row again with the same icon: keep the image. A new
        // NSImage redraws (pack icons run their drawing handler) and relays out at the next display.
        let pointSize = SidebarStyle.workspaceSymbolPointSize
        let faviconStyle = SidebarFaviconStyle.tunable.value
        if let configured, configured.icon == icon, configured.pointSize == pointSize, configured.faviconStyle == faviconStyle { return }
        configured = (icon, pointSize, faviconStyle)
        self.icon = icon
        appliedLayoutKey = nil
        isHidden = !Self.showsIcon(icon)
        emoji.isHidden = true
        faviconDrawing = nil
        switch icon {
        case let .emoji(text, chip)?:
            emoji.text = text
            emoji.fill = chip == nil ? 0.86 : 0.7
            emoji.isHidden = false
            imageView.isHidden = true
        case let .symbol(name, _)?:
            let config = SidebarStyle.glyphConfig
            // A workspace's icon is data (the user's pick, synced or imported): only a public symbol, else the terminal.
            imageView.image = NSImage.systemSymbol(name, fallback: nil)?.withSymbolConfiguration(config)
                ?? NSImage.icon(.terminal, size: SidebarStyle.kindGlyphSize)
            inkKey = "symbol|\(name)|\(pointSize)"
            imageView.isHidden = false
        case let .favicon(favicon)?:
            showFavicon(favicon)
            imageView.isHidden = false
        case .pagePlaceholder?:
            // The favicon's slot and size, as a symbol draws (`SidebarFaviconRenditions` has no image to treat yet).
            // The browser tab's own globe (`WorkspaceIcon.pagePlaceholderIcon`), as its tab draws it.
            let name = WorkspaceIcon.pagePlaceholderIcon
            imageView.image = NSImage.icon(name, size: Self.packSide)
            inkKey = "icon|\(name.rawValue)|\(pointSize)"
            imageView.isHidden = false
        case let .page(name)?:
            // A cmux page's own pack icon (a Cloud desktop's cloud) in the favicon's slot, at the favicon's size: it is
            // the page's favicon, so it matches the site favicons beside it (Leo: "dont have such a dinky cloud icon").
            imageView.image = NSImage.icon(name, size: Self.pageSide)
            inkKey = "icon|\(name.rawValue)|\(pointSize)"
            imageView.isHidden = false
        case .swatch?, nil:
            imageView.image = nil
            imageView.isHidden = true
        }
        needsDisplay = true
        needsLayout = true
    }

    override func updateLayer() {
        let scale = window?.backingScaleFactor ?? 2
        performWithTheme {
            let tint: NSColor? = if case let .symbol(_, tint)? = icon {
                symbolInk ?? tint.map(SidebarStyle.color) ?? Palette.textSecondary
            } else if case .page? = icon {
                symbolInk ?? Palette.textSecondary
            } else if icon == .pagePlaceholder {
                symbolInk ?? Palette.textSecondary
            } else if icon == nil {
                Palette.textSecondary
            } else {
                nil
            }
            let swatchColor: NSColor? = switch icon {
            case let .swatch(color)?: SidebarStyle.color(color)
            case let .emoji(_, chip?)?: SidebarStyle.color(chip).withAlphaComponent(Self.chipAlpha)
            default: nil
            }
            let swatchHidden = swatchColor == nil
            let layerKey: LayerKey?
            if shownFavicon == nil {
                let tintKey = tint.flatMap(ColorKey.init)
                let swatchKey = swatchColor.flatMap(ColorKey.init)
                if (tint == nil || tintKey != nil), (swatchColor == nil || swatchKey != nil) {
                    layerKey = LayerKey(icon: icon, tint: tintKey, swatchHidden: swatchHidden, swatchColor: swatchKey, scale: scale)
                } else {
                    layerKey = nil
                }
            } else {
                layerKey = nil
            }
            if let layerKey, appliedLayerKey == layerKey { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if let tint { imageView.setTint(tint) }
            if let favicon = shownFavicon { themeFavicon(favicon) }
            if let swatchColor {
                swatch.isHidden = false
                swatch.backgroundColor = swatchColor.cgColor
            } else {
                swatch.isHidden = true
            }
            CATransaction.commit()
            appliedLayerKey = layerKey
            onUpdateLayer?()
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        // A favicon's bitmap is made at the drawn pixel size: a new scale makes it again.
        if let favicon = shownFavicon { showFavicon(favicon) }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        if let favicon = shownFavicon, faviconDrawing?.pixels != faviconPixels { showFavicon(favicon) }
        let glyphSide = SidebarStyle.workspaceGlyphSide
        let dotSize = SidebarStyle.dotSize
        let rowGlyphOpticalSide = SidebarStyle.rowGlyphOpticalSide
        let rowFaviconOpticalSide = SidebarStyle.rowFaviconOpticalSide
        let scale = max(1, window?.backingScaleFactor ?? 2)
        let key = LayoutKey(
            size: bounds.size,
            icon: icon,
            leadsWithInk: leadsWithInk,
            inkKey: inkKey,
            glyphSide: glyphSide,
            dotSize: dotSize,
            rowGlyphOpticalSide: rowGlyphOpticalSide,
            rowFaviconOpticalSide: rowFaviconOpticalSide,
            faviconTreatment: faviconDrawing?.treatment,
            scale: scale
        )
        if appliedLayoutKey == key { return }
        // A row's icon column can be wider than the glyph (the comfortable 20 pt box): the glyph keeps its own
        // `iconBox` square, centered in the column, so density moves the column and not the glyph's size.
        // `leadsWithInk`: each glyph's drawn ink starts at x 0 by `SidebarStyle.iconColumnGlyphX`; the chip, the dot and
        // the emoji's square are their own ink, a symbol or favicon image is measured (`SidebarGlyphInk`).
        let side = min(bounds.width, bounds.height, glyphSide)
        let square = CGRect(x: 0, y: 0, width: side, height: side)
        let content = CGRect(x: leadsWithInk ? SidebarStyle.iconColumnGlyphX(leading: 0, ink: square) : (bounds.width - side) / 2,
                             y: (bounds.height - side) / 2, width: side, height: side)
        let nextImageFrame = leadsWithInk ? leadingImageFrame(side: side) ?? content : content
        if imageView.frame != nextImageFrame { imageView.frame = nextImageFrame }
        if shownFavicon != nil { layoutFavicon(content: content) }
        if emoji.frame != content { emoji.frame = content }
        // A bare emoji's ink is narrower than its square: it starts its ink at the edge; on a chip it centers in it.
        if case .emoji(_, nil)? = icon { emoji.leadsWithInk = leadsWithInk } else { emoji.leadsWithInk = false }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if case .emoji(_, _?)? = icon {
            // The chip fills the icon square behind the emoji.
            if swatch.frame != content { swatch.frame = content }
            let radius = bounds.height * 0.25
            if swatch.cornerRadius != radius { swatch.cornerRadius = radius }
        } else {
            // A leading dot centers in the rows' one optical glyph square, on the line every row glyph centers on (#42431).
            let x = leadsWithInk ? ((rowGlyphOpticalSide - dotSize) / 2 * scale).rounded() / scale
                : (bounds.width - dotSize) / 2
            let dotFrame = CGRect(x: x, y: (bounds.height - dotSize) / 2, width: dotSize, height: dotSize)
            if swatch.frame != dotFrame { swatch.frame = dotFrame }
            if swatch.cornerRadius != dotSize / 2 { swatch.cornerRadius = dotSize / 2 }
        }
        CATransaction.commit()
        appliedLayoutKey = key
        onLayoutPass?()
        needsDisplay = true
    }

    /// The image view's frame that draws the shown symbol or favicon at the rows' one optical size
    /// (`SidebarStyle.rowGlyphOptics`): its measured ink's larger side is that size, its ink centers in that square from x 0
    /// and vertically (#42431), on the pixel grid. A favicon with a transparent margin (an app icon) draws larger than its square so its
    /// ink matches a full-bleed mark's. Nil without a measurable image.
    private func leadingImageFrame(side: CGFloat) -> CGRect? {
        guard let image = imageView.image, image.size.width > 0, image.size.height > 0,
              let ink = SidebarGlyphInk.shared.box(of: image, glyph: inkKey) else { return nil }
        // A favicon and a cmux page's own icon (its favicon) take the tab's favicon size; a symbol, an emoji's glyph and
        // the pack's other icons the glyphs' (#49583).
        let optics = drawsAtFaviconSize ? SidebarStyle.rowFaviconOptics : SidebarStyle.rowGlyphOptics
        return optics.frame(imageSize: image.size, ink: ink, leading: 0, centerY: bounds.midY,
                                                 flipped: isFlipped, scale: window?.backingScaleFactor ?? 2)
    }

    // MARK: Favicon (Lawrence msg 19869: legible on light and dark)

    /// The favicon shown, if the icon is one.
    private var shownFavicon: SidebarFavicon? { if case let .favicon(favicon)? = icon { favicon } else { nil } }
    /// Whether the shown icon draws at the favicon's optical size: a favicon, or a cmux page's own icon in its slot.
    private var drawsAtFaviconSize: Bool {
        if shownFavicon != nil { return true }
        if case .page? = icon { return true }
        return false
    }
    private var backingScale: CGFloat { window?.backingScaleFactor ?? 2 }
    private func snap(_ value: CGFloat) -> CGFloat { (value * backingScale).rounded() / backingScale }
    /// A pack icon's raster side: the tab's icon box the row draws it at (`SidebarStyle.rowGlyphOptics`), so the row
    /// shows the tab's very image at the tab's size (Lucas 2026-11-14).
    static var packSide: CGFloat { SidebarStyle.rowGlyphOptics.box ?? SidebarStyle.kindGlyphSize }
    /// A cmux page's own icon's raster side: the favicon's box (`SidebarStyle.rowFaviconOptics`), so the icon drawn at
    /// the favicon's larger frame stays sharp.
    static var pageSide: CGFloat {
        SidebarStyle.rowFaviconOptics.box ?? SidebarStyle.rowFaviconOpticalSide * 4 / 3
    }
    /// The favicon's bitmap side: the tab's icon box the row draws it at (`SidebarStyle.rowGlyphOptics`), so it renders
    /// at its drawn size and stays sharp.
    private var faviconSide: CGFloat {
        max(1 / backingScale, snap(SidebarStyle.rowFaviconOptics.box ?? SidebarStyle.rowFaviconOpticalSide * 4 / 3))
    }
    /// The pixel side the favicon's bitmap is made at now (`SidebarFaviconRenditions.drawing`).
    private var faviconPixels: Int { max(1, Int((faviconSide * max(2, backingScale)).rounded())) }

    /// Hands the image view `favicon` as the favicon style draws it on the sidebar ground in this view's theme, and
    /// lays out again when the drawing changed (its ink box, `SidebarGlyphInk`, is keyed by the treatment).
    private func showFavicon(_ favicon: SidebarFavicon) {
        renditions.onStyleChange = { [weak self] in self?.faviconStyleChanged() }
        let drawing = performWithTheme {
            renditions.drawing(favicon, side: faviconSide, scale: backingScale,
                               ground: SidebarFaviconRenditions.groundLuminance(SidebarStyle.ground))
        }
        faviconDrawing = drawing
        inkKey = "favicon|\(UInt(bitPattern: ObjectIdentifier(favicon.image).hashValue))|\(drawing.treatment)"
        if imageView.image !== drawing.image {
            imageView.image = drawing.image
            needsLayout = true
        }
    }

    /// Inside `updateLayer`'s theme: a theme change can change the drawing (a mono icon tints on dark, not on light;
    /// a plate is light on dark); a template takes the label colour.
    private func themeFavicon(_ favicon: SidebarFavicon) { // theme-scoped
        showFavicon(favicon)
        if faviconDrawing?.isTemplate == true { imageView.setTint(symbolInk ?? Palette.textPrimary) }
    }

    /// Puts a treated favicon on the pixel grid at its drawn side; `content` is the glyph's square in the icon column.
    /// The original treatment keeps the frame it always had.
    private func layoutFavicon(content: CGRect) {
        guard let drawing = faviconDrawing, drawing.treatment != .original else { return }
        let side = SidebarStyle.rowFaviconOpticalSide
        // Leading with ink, `leadingImageFrame` already sized it to the favicon's size.
        if !leadsWithInk {
            imageView.frame = CGRect(x: snap(content.midX - side / 2), y: snap(content.midY - side / 2), width: side, height: side)
        }
    }

    private func faviconStyleChanged() {
        guard let favicon = shownFavicon else { return }
        configured?.faviconStyle = SidebarFaviconStyle.tunable.value
        showFavicon(favicon)
        needsDisplay = true
        needsLayout = true
    }
}
