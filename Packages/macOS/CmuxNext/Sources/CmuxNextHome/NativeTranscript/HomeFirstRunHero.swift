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
        monogram = !letters ? nil : text.map(MonogramAvatar.init(initials:))
            ?? (name.isEmpty ? MonogramAvatar(initials: HomeChiefAvatar.defaultText) : MonogramAvatar(name: name))
        picture.layer?.contents = image ?? monogramImage()
        picture.isHidden = image == nil && monogram == nil
        glyph.stringValue = image == nil && monogram == nil ? text ?? "" : ""
        glyph.isHidden = !picture.isHidden || text == nil
        needsLayout = true
    }

    /// The monogram at the face's size in this view's appearance; nil without one.
    private func monogramImage() -> NSImage? {
        let light = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) != .darkAqua
        return monogram?.image(side: Self.pictureSide * scale, light: light)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if monogram != nil { picture.layer?.contents = monogramImage() }
    }

    func applyScale(_ scale: CGFloat) {
        guard self.scale != scale else { return }
        self.scale = scale
        if monogram != nil { picture.layer?.contents = monogramImage() }
        // The face is a picture-sized emoji, not body text: it scales with the picture.
        glyph.font = .systemFont(ofSize: Self.glyphSize * scale)
        title.font = .systemFont(ofSize: TypeScale.Base.title * scale, weight: TypeScale.emphasis)
        body.font = .systemFont(ofSize: TypeScale.Base.detail * scale)
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    func applyColors(primary: NSColor, secondary: NSColor) { // theme-scoped
        glyph.textColor = primary
        title.textColor = primary
        body.textColor = secondary
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    private func wrappedHeights(for width: CGFloat) -> (title: CGFloat, body: CGFloat) {
        let key = TextHeightsKey(width: width, scale: scale, backingScale: window?.backingScaleFactor ?? 2)
        if let cached = cachedTextHeights, cached.key == key { return (cached.title, cached.body) }
        let titleHeight = ceil(title.size(forWidth: width).height)
        let bodyHeight = ceil(body.size(forWidth: width).height)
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
        let side = Self.pictureSide * scale
        let face = CGRect(x: (width - side) / 2, y: 0, width: side, height: side)
        picture.frame = face
        picture.layer?.cornerRadius = side / 2
        let gh = glyphHeight()
        glyph.frame = CGRect(x: 0, y: face.midY - gh / 2, width: width, height: gh)
        let heights = wrappedHeights(for: width)
        title.frame = CGRect(x: 0, y: face.maxY + Self.titleGap * scale, width: width, height: heights.title)
        body.frame = CGRect(x: 0, y: title.frame.maxY + Self.bodyGap * scale, width: width, height: heights.body)
    }
}
