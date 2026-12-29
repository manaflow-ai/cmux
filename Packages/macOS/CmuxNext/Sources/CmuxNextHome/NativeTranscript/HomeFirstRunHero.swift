import AppKit
import CmuxNextDesign
import CmuxNextHomeModel
import MessagesLabHome

/// The top of the empty Chief conversation (`HomeFirstRunView`): the Chief's face, large, over two
/// lines that say what the Chief does today: it takes what you want done, does quick things
/// itself, hands longer work to agents in workspaces of their own, and reports back here. Leo
/// 2026-10-19: the old screen did not say what was there. The face is the header's (the
/// profile's picture or text, else the name's iMessage-style monogram, `MonogramAvatar`), set by the host.
final class HomeFirstRunHero: NSView {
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

    private struct ColorsKey: Equatable {
        let primary: ColorKey
        let secondary: ColorKey
    }

    private struct MonogramKey: Equatable {
        let monogram: MonogramAvatar
        let side: CGFloat
        let light: Bool
    }

    private struct LayoutKey: Equatable {
        let size: CGSize
        let scale: CGFloat
        let glyphHeight: CGFloat
        let titleHeight: CGFloat
        let bodyHeight: CGFloat
    }

    /// The profile's picture, drawn as the layer's contents.
    let picture = NSView()
    /// The text face when there is no picture: the profile's emoji (letters draw as the monogram).
    let glyph = ChromeLabel(labelWithString: "")
    let title = ChromeLabel(labelWithString: HomeStrings.firstRunHeroTitle)
    let body = ChromeLabel(wrappingLabelWithString: HomeStrings.firstRunHeroBody)
    private var scale: CGFloat = 1
    struct TextHeightsKey: Equatable {
        let width: CGFloat
        let scale: CGFloat
        let backingScale: CGFloat
    }
    struct GlyphHeightKey: Equatable {
        let text: String
        let scale: CGFloat
        let backingScale: CGFloat
    }
    private(set) var cachedTextHeights: (key: TextHeightsKey, title: CGFloat, body: CGFloat)?
    private(set) var cachedGlyphHeight: (key: GlyphHeightKey, height: CGFloat)?
    /// The monogram drawn as the picture when there is no picture and no emoji; nil otherwise.
    private(set) var monogram: MonogramAvatar?
    private var cachedMonogram: (key: MonogramKey, image: NSImage)?
    private var appliedColorsKey: ColorsKey?
    private var appliedLayoutKey: LayoutKey?
    var renderMonogramImage: @MainActor (MonogramAvatar, CGFloat, Bool) -> NSImage = { $0.image(side: $1, light: $2) }
    var measureWrappedHeight: @MainActor (ChromeLabel, CGFloat) -> CGFloat = { ceil($0.size(forWidth: $1).height) }
    var onApplyColors: (@MainActor () -> Void)?
    var onLayoutPass: (@MainActor () -> Void)?

    static let pictureSide: CGFloat = 72
    static let glyphSize: CGFloat = 56
    static let titleGap: CGFloat = 6
    static let bodyGap: CGFloat = 4

    override init(frame: NSRect) {
        super.init(frame: frame)
        picture.wantsLayer = true
        picture.layer?.contentsGravity = .resizeAspectFill
        picture.layer?.masksToBounds = true
        picture.setAccessibilityElement(false)
        glyph.font = .systemFont(ofSize: Self.glyphSize)
        glyph.alignment = .center
        glyph.setAccessibilityElement(false)
        title.font = .systemFont(ofSize: TypeScale.Base.title, weight: TypeScale.emphasis)
        title.alignment = .center
        title.lineBreakMode = .byTruncatingTail
        title.setAccessibilityRole(.staticText)
        body.font = .systemFont(ofSize: TypeScale.Base.detail)
        body.alignment = .center
        body.maximumNumberOfLines = 0
        body.setAccessibilityRole(.staticText)
        for view in [picture, glyph, title, body] { addSubview(view) }
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }

    nonisolated override var isFlipped: Bool { true }

    /// The Chief's face: its picture, else its emoji, else the monogram of its letters or of `name`
    /// ("Chief" is CH; an empty name is the default Chief's CH).
    func setAvatar(picture image: NSImage?, text: String?, name: String) {
        let letters = image == nil && (text.map(MonogramAvatar.isMonogram) ?? true)
        let nextMonogram: MonogramAvatar? = !letters ? nil : text.map(MonogramAvatar.init(initials:))
            ?? (name.isEmpty ? MonogramAvatar(initials: HomeChiefAvatar.defaultText) : MonogramAvatar(name: name))
        let nextPictureHidden = image == nil && nextMonogram == nil
        let nextGlyph = image == nil && nextMonogram == nil ? text ?? "" : ""
        let nextGlyphHidden = !nextPictureHidden || text == nil
        monogram = nextMonogram
        let nextContents: Any? = image ?? monogramImage()
        if (picture.layer?.contents as AnyObject?) !== (nextContents as AnyObject?) {
            picture.layer?.contents = nextContents
        }
        if picture.isHidden != nextPictureHidden { picture.isHidden = nextPictureHidden }
        if glyph.stringValue != nextGlyph {
            glyph.stringValue = nextGlyph
            cachedGlyphHeight = nil
            appliedLayoutKey = nil
        }
        if glyph.isHidden != nextGlyphHidden { glyph.isHidden = nextGlyphHidden }
        needsLayout = true
    }

    /// The monogram at the face's size in this view's appearance; nil without one.
    private func monogramImage() -> NSImage? {
        guard let monogram else { return nil }
        let light = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) != .darkAqua
        let key = MonogramKey(monogram: monogram, side: Self.pictureSide * scale, light: light)
        if let cached = cachedMonogram, cached.key == key { return cached.image }
        let image = renderMonogramImage(monogram, key.side, light)
        cachedMonogram = (key, image)
        return image
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if monogram != nil {
            let next = monogramImage()
            if (picture.layer?.contents as AnyObject?) !== (next as AnyObject?) {
                picture.layer?.contents = next
            }
        }
    }

    func applyScale(_ scale: CGFloat) {
        guard self.scale != scale else { return }
        self.scale = scale
        if monogram != nil { picture.layer?.contents = monogramImage() }
        // The face is a picture-sized emoji, not body text: it scales with the picture.
        glyph.font = .systemFont(ofSize: Self.glyphSize * scale)
        title.font = .systemFont(ofSize: TypeScale.Base.title * scale, weight: TypeScale.emphasis)
        body.font = .systemFont(ofSize: TypeScale.Base.detail * scale)
        cachedGlyphHeight = nil
        cachedTextHeights = nil
        appliedLayoutKey = nil
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    func applyColors(primary: NSColor, secondary: NSColor) { // theme-scoped
        let key: ColorsKey?
        if let primaryKey = ColorKey(primary), let secondaryKey = ColorKey(secondary) {
            key = ColorsKey(primary: primaryKey, secondary: secondaryKey)
        } else {
            key = nil
        }
        if let key, appliedColorsKey == key { return }
        glyph.textColor = primary
        title.textColor = primary
        body.textColor = secondary
        appliedColorsKey = key
        onApplyColors?()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    private func wrappedHeights(for width: CGFloat) -> (title: CGFloat, body: CGFloat) {
        let key = TextHeightsKey(width: width, scale: scale, backingScale: window?.backingScaleFactor ?? 2)
        if let cached = cachedTextHeights, cached.key == key { return (cached.title, cached.body) }
        let titleHeight = measureWrappedHeight(title, width)
        let bodyHeight = measureWrappedHeight(body, width)
        cachedTextHeights = (key, titleHeight, bodyHeight)
        return (titleHeight, bodyHeight)
    }

    private func glyphHeight() -> CGFloat {
        let key = GlyphHeightKey(text: glyph.stringValue, scale: scale, backingScale: window?.backingScaleFactor ?? 2)
        if let cached = cachedGlyphHeight, cached.key == key { return cached.height }
        let height = ceil(glyph.intrinsicContentSize.height)
        cachedGlyphHeight = (key, height)
        return height
    }

    /// The hero's height in a column `width` wide: the face, the title and the wrapped body.
    func height(for width: CGFloat) -> CGFloat {
        let side = Self.pictureSide * scale
        let heights = wrappedHeights(for: width)
        return side + Self.titleGap * scale + heights.title + Self.bodyGap * scale + heights.body
    }

    override func layout() {
        super.layout()
        let width = bounds.width
        let glyphHeight = glyphHeight()
        let heights = wrappedHeights(for: width)
        let titleHeight = heights.title
        let bodyHeight = heights.body
        let key = LayoutKey(size: bounds.size, scale: scale, glyphHeight: glyphHeight, titleHeight: titleHeight, bodyHeight: bodyHeight)
        if appliedLayoutKey == key { return }
        let side = Self.pictureSide * scale
        let face = CGRect(x: (width - side) / 2, y: 0, width: side, height: side)
        if picture.frame != face { picture.frame = face }
        if picture.layer?.cornerRadius != side / 2 { picture.layer?.cornerRadius = side / 2 }
        let glyphFrame = CGRect(x: 0, y: face.midY - glyphHeight / 2, width: width, height: glyphHeight)
        if glyph.frame != glyphFrame { glyph.frame = glyphFrame }
        let titleFrame = CGRect(x: 0, y: face.maxY + Self.titleGap * scale, width: width, height: titleHeight)
        if title.frame != titleFrame { title.frame = titleFrame }
        let bodyFrame = CGRect(x: 0, y: titleFrame.maxY + Self.bodyGap * scale, width: width, height: bodyHeight)
        if body.frame != bodyFrame { body.frame = bodyFrame }
        appliedLayoutKey = key
        onLayoutPass?()
    }
}
