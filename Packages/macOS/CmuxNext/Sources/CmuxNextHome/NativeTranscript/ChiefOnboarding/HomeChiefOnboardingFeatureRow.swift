import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// One line of what Chief does on Meet Chief's card, as the lab's capability row: a 26 point rounded tile with the
/// glyph, then a short title over one sentence, centred on the tile. Information only: it takes no click.
final class HomeChiefOnboardingFeatureRow: NSView {
    let tile = NSView()
    let glyph = NSImageView()
    let title: ChromeLabel
    let detail: ChromeLabel
    let icon: IconName
    private var scale: CGFloat = 1

    static let tileSide: CGFloat = 26
    static let tileRadius: CGFloat = 7
    static let glyphSide: CGFloat = 14
    static let glyphGap: CGFloat = 10
    static let titleGap: CGFloat = 1
    /// ChromeLabel's own text inset: a label's frame starts this far before its first letter.
    static let labelInset: CGFloat = 2

    init(icon: IconName, title: String, detail: String) {
        self.icon = icon
        self.title = ChromeLabel(labelWithString: title)
        self.detail = ChromeLabel(wrappingLabelWithString: detail)
        super.init(frame: .zero)
        tile.wantsLayer = true
        tile.setAccessibilityElement(false)
        glyph.imageScaling = .scaleProportionallyDown
        glyph.setAccessibilityElement(false)
        tile.addSubview(glyph)
        self.title.isSelectable = false
        self.title.lineBreakMode = .byTruncatingTail
        self.detail.isSelectable = false
        self.detail.maximumNumberOfLines = 0
        for view in [tile, self.title, self.detail] as [NSView] { addSubview(view) }
        // VoiceOver reads the row as one line: its title, then its sentence.
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel("\(title). \(detail)")
        applyScale(1)
    }

    required init?(coder: NSCoder) { nil }

    nonisolated override var isFlipped: Bool { true }

    func applyScale(_ scale: CGFloat) {
        self.scale = scale
        glyph.image = NSImage.icon(icon, size: Self.glyphSide * scale)
        tile.layer?.cornerRadius = Self.tileRadius * scale
        title.font = .systemFont(ofSize: TypeScale.Base.body * scale, weight: TypeScale.emphasis)
        detail.font = .systemFont(ofSize: TypeScale.Base.detail * scale)
        needsLayout = true
    }

    func applyColors(primary: NSColor, secondary: NSColor, tile fill: NSColor) { // theme-scoped
        title.textColor = primary
        detail.textColor = secondary
        glyph.contentTintColor = primary
        tile.layer?.backgroundColor = fill.cgColor
    }

    private var textX: CGFloat { (Self.tileSide + Self.glyphGap - Self.labelInset) * scale }

    private func textHeight(_ inner: CGFloat) -> CGFloat {
        ceil(title.intrinsicContentSize.height) + Self.titleGap * scale + ceil(detail.size(forWidth: inner).height)
    }

    /// The row's height in a column `width` wide.
    func height(for width: CGFloat) -> CGFloat {
        max(Self.tileSide * scale, textHeight(max(0, width - textX + Self.labelInset * scale)))
    }

    override func layout() {
        super.layout()
        let inner = max(0, bounds.width - textX + Self.labelInset * scale)
        let side = Self.tileSide * scale, text = textHeight(inner)
        tile.frame = CGRect(x: 0, y: ((bounds.height - side) / 2).rounded(), width: side, height: side)
        let glyphSide = Self.glyphSide * scale
        glyph.frame = CGRect(x: (side - glyphSide) / 2, y: (side - glyphSide) / 2, width: glyphSide, height: glyphSide)
        var y = ((bounds.height - text) / 2).rounded()
        let titleHeight = ceil(title.intrinsicContentSize.height)
        title.frame = CGRect(x: textX, y: y, width: inner, height: titleHeight)
        y += titleHeight + Self.titleGap * scale
        detail.frame = CGRect(x: textX, y: y, width: inner, height: ceil(detail.size(forWidth: inner).height))
    }
}
