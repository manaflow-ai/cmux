import AppKit
import CmuxNextDesign

/// The first thing Chief offers on a Mac with nothing connected: start on Particle-1 now, with no account and no
/// install. One wide glass capsule (``HomeChiefGlassControl``), the model pill's larger sibling: Particle-1's mark,
/// "Start free with Particle-1" over what it is ("Free · Non-ZDR, shared for training"), and an
/// arrow in the accent's disc at its end, concentric with the capsule. The whole capsule is the button.
final class HomeChiefOnboardingParticleOption: HomeChiefGlassControl {
    private let mark = HomeChiefHarnessMark()
    private let title = ChromeLabel(labelWithString: HomeChiefOnboardingStrings.startParticle)
    private let detail = ChromeLabel(labelWithString: HomeChiefOnboardingStrings.particleSubtitle)
    private let disc = NSView()
    private let arrow = NSImageView()
    private var scale: CGFloat = 1
    /// The chat's accent and the ink on it; clear until the first ``applyInk(_:accent:onAccent:)``.
    private var accent = NSColor.clear
    private var onAccent = NSColor.clear

    private static let height: CGFloat = 52
    private static let padLeading: CGFloat = 16
    private static let markSide: CGFloat = 20
    private static let gap: CGFloat = 11
    /// The disc, 14 points in from the capsule's end: its radius (12) is the capsule's (26) less that.
    private static let discSide: CGFloat = 24
    private static let discInset: CGFloat = 14

    init() {
        // A large control: it presses in less than the pill does.
        super.init(cornerRadius: Self.height / 2, pressed: 0.985)
        mark.harness = HomeChiefOnboardingEngine.particle
        body.addSubview(mark)
        for label in [title, detail] {
            label.isSelectable = false
            label.lineBreakMode = .byTruncatingTail
            label.setAccessibilityElement(false)
            body.addSubview(label)
        }
        disc.wantsLayer = true
        body.addSubview(disc)
        arrow.imageScaling = .scaleProportionallyUpOrDown
        arrow.setAccessibilityElement(false)
        body.addSubview(arrow)
        setAccessibilityLabel(HomeChiefOnboardingStrings.startParticle)
        setAccessibilityHelp(HomeChiefOnboardingStrings.particleSubtitle)
        applyScale(1)
    }

    required init?(coder: NSCoder) { nil }

    func applyScale(_ scale: CGFloat) {
        self.scale = scale
        title.font = .systemFont(ofSize: TypeScale.Base.body * scale, weight: TypeScale.emphasis)
        detail.font = .systemFont(ofSize: TypeScale.Base.caption * scale)
        mark.side = Self.markSide * scale
        arrow.image = NSImage(systemSymbolName: "arrow.right", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11 * scale, weight: .semibold))
        cornerRadius = height / 2
        disc.layer?.cornerRadius = Self.discSide * scale / 2 // radius-allow: a disc, concentric with the capsule's end
        needsLayout = true
    }

    /// The capsule's inks, and the chat's accent with the ink on it for the arrow's disc.
    func applyInk(_ ink: HomeChiefOnboardingInk, accent: NSColor, onAccent: NSColor) { // theme-scoped
        self.accent = accent
        self.onAccent = onAccent
        applyInk(ink)
    }

    override func paintContent() { // theme-scoped
        title.textColor = ink.text
        detail.textColor = ink.secondary
        mark.applyInk(ink.text, dark: ink.isDark)
        disc.layer?.backgroundColor = accent.cgColor
        arrow.contentTintColor = onAccent
    }

    var height: CGFloat { Self.height * scale }

    override func layout() {
        super.layout()
        let mid = bounds.height / 2
        let x = Self.padLeading * scale
        let side = Self.discSide * scale
        disc.frame = CGRect(x: bounds.width - Self.discInset * scale - side, y: (mid - side / 2).rounded(), width: side, height: side)
        let glyph = 13 * scale
        arrow.frame = CGRect(x: (disc.frame.midX - glyph / 2).rounded(), y: (disc.frame.midY - glyph / 2).rounded(), width: glyph, height: glyph)
        let textX = x + mark.side + Self.gap * scale
        let room = max(0, disc.frame.minX - Self.gap * scale - textX)
        let titleSize = title.naturalSize, detailSize = detail.naturalSize
        let block = ceil(titleSize.height) + 1 + ceil(detailSize.height)
        let top = (mid - block / 2).rounded()
        title.frame = CGRect(x: textX, y: top, width: min(ceil(titleSize.width), room), height: ceil(titleSize.height))
        detail.frame = CGRect(x: textX, y: title.frame.maxY + 1, width: min(ceil(detailSize.width), room), height: ceil(detailSize.height))
        mark.frame = CGRect(x: x, y: (mid - mark.side / 2).rounded(), width: mark.side, height: mark.side)
    }
}
