import AppKit
import CmuxNextDesign

/// The notice under the harness cards while Particle-1 is picked, as the lab's `.harness-notice`: 8 by 10 points
/// of padding on the warning fill with a hairline, a 9 point radius, the warning triangle (14) 8 points before the
/// text, and the text (11 on 15 point lines): its title in bold, then its line.
final class HomeChiefOnboardingNotice: NSView {
    private let icon = NSImageView()
    private let text = ChromeLabel(wrappingLabelWithString: "")
    private var scale: CGFloat = 1
    private var ink: HomeChiefOnboardingInk?

    static let padX: CGFloat = 10
    static let padY: CGFloat = 8
    static let radius: CGFloat = 9
    static let iconSide: CGFloat = 14
    static let gap: CGFloat = 8
    static let lineHeight: CGFloat = 15
    static let labelInset: CGFloat = 2

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        icon.imageScaling = .scaleProportionallyDown
        icon.setAccessibilityElement(false)
        text.isSelectable = false
        text.maximumNumberOfLines = 0
        text.setAccessibilityElement(false)
        addSubview(icon)
        addSubview(text)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel("\(HomeChiefOnboardingStrings.particleNoticeTitle) \(HomeChiefOnboardingStrings.particleNotice)")
        applyScale(1)
    }

    required init?(coder: NSCoder) { nil }

    nonisolated override var isFlipped: Bool { true }

    func applyScale(_ scale: CGFloat) {
        self.scale = scale
        layer?.cornerRadius = Self.radius * scale
        let config = NSImage.SymbolConfiguration(pointSize: Self.iconSide * scale * 0.86, weight: TypeScale.emphasis)
        icon.image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: nil)?.withSymbolConfiguration(config)
        restyle()
        needsLayout = true
    }

    func applyInk(_ ink: HomeChiefOnboardingInk) { // theme-scoped
        self.ink = ink
        layer?.backgroundColor = ink.warnFill.cgColor
        layer?.borderColor = ink.warnBorder.cgColor
        layer?.borderWidth = 1 / max(1, window?.backingScaleFactor ?? 2)
        icon.contentTintColor = ink.warnIcon
        restyle()
    }

    private func restyle() {
        let size = TypeScale.Base.caption * scale
        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = Self.lineHeight * scale
        paragraph.maximumLineHeight = Self.lineHeight * scale
        let body = NSMutableAttributedString(string: HomeChiefOnboardingStrings.particleNoticeTitle, attributes: [
            .font: NSFont.systemFont(ofSize: size, weight: TypeScale.emphasis), .foregroundColor: ink?.text ?? NSColor.labelColor,
            .paragraphStyle: paragraph,
        ])
        body.append(NSAttributedString(string: " " + HomeChiefOnboardingStrings.particleNotice, attributes: [
            .font: NSFont.systemFont(ofSize: size), .foregroundColor: ink?.warnText ?? NSColor.secondaryLabelColor, .paragraphStyle: paragraph,
        ]))
        text.attributedStringValue = body
    }

    private func textWidth(_ width: CGFloat) -> CGFloat {
        max(0, width - 2 * Self.padX * scale - (Self.iconSide + Self.gap) * scale)
    }

    /// The notice's height when `width` wide.
    func height(for width: CGFloat) -> CGFloat {
        let inner = textWidth(width)
        let textHeight = ceil(text.size(forWidth: inner + 2 * Self.labelInset * scale).height)
        return ceil(2 * Self.padY * scale + max(textHeight, Self.iconSide * scale))
    }

    override func layout() {
        super.layout()
        let s = scale, x0 = Self.padX * s, y0 = Self.padY * s, side = Self.iconSide * s
        // The icon sits 1 point down, on the first line (`margin-top: 1px`).
        icon.frame = CGRect(x: x0, y: y0 + 1 * s, width: side, height: side)
        let inner = textWidth(bounds.width)
        let textX = x0 + side + Self.gap * s
        let textHeight = ceil(text.size(forWidth: inner + 2 * Self.labelInset * s).height)
        text.frame = CGRect(x: textX - Self.labelInset * s, y: y0, width: inner + 2 * Self.labelInset * s, height: textHeight)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if let ink { applyInk(ink) }
    }
}
