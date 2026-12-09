import AppKit
import CmuxNextDesign

/// The one control under Chief's "You can change the model here:": a glass capsule (``HomeChiefGlassControl``) with
/// the harness's mark, the running model, the effort and permission mode, and a chevron. A click opens the picker
/// (``HomeChiefPickerController``), which holds the harness, model, effort and permission mode together. It opens on
/// Return, Space or the Down arrow while it has the keyboard.
final class HomeChiefModelPill: HomeChiefGlassControl {
    private let mark = HomeChiefHarnessMark()
    private let title = ChromeLabel(labelWithString: "")
    private let detail = ChromeLabel(labelWithString: "")
    private let chevron = NSImageView()
    private var scale: CGFloat = 1

    static let height: CGFloat = 32
    private static let padLeading: CGFloat = 10
    private static let padTrailing: CGFloat = 11
    private static let gap: CGFloat = 7
    private static let markSide: CGFloat = 15
    private static let chevronSide: CGFloat = 9

    init() {
        super.init(cornerRadius: Self.height / 2)
        for label in [title, detail] {
            label.isSelectable = false
            label.lineBreakMode = .byTruncatingTail
            label.setAccessibilityElement(false)
            body.addSubview(label)
        }
        body.addSubview(mark)
        chevron.imageScaling = .scaleProportionallyUpOrDown
        chevron.setAccessibilityElement(false)
        body.addSubview(chevron)
        setAccessibilityRole(.popUpButton)
        // The Down arrow opens it too, as a pop-up button's does.
        keys.insert(125)
        applyScale(1)
    }

    required init?(coder: NSCoder) { nil }

    /// The harness, the model's name and the line after it ("High · Bypass").
    func show(harness: String?, model: String, detail text: String) {
        mark.harness = harness
        title.stringValue = model
        detail.stringValue = text
        setAccessibilityLabel(HomeChiefOnboardingStrings.pill(model: model, detail: text))
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    func applyScale(_ scale: CGFloat) {
        self.scale = scale
        title.font = .systemFont(ofSize: TypeScale.Base.body * scale, weight: TypeScale.emphasis)
        detail.font = .systemFont(ofSize: TypeScale.Base.detail * scale)
        mark.side = Self.markSide * scale
        chevron.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: Self.chevronSide * scale, weight: .semibold))
        cornerRadius = height / 2
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    override func paintContent() { // theme-scoped
        title.textColor = ink.text
        detail.textColor = ink.secondary
        mark.applyInk(ink.text, dark: ink.isDark)
        chevron.contentTintColor = ink.tertiary
    }

    var height: CGFloat { Self.height * scale }

    /// The capsule's width: its mark, texts and chevron with their gaps.
    var fittingWidth: CGFloat {
        let texts = ceil(title.naturalSize.width) + (detail.stringValue.isEmpty ? 0 : Self.gap * scale + ceil(detail.naturalSize.width))
        return (Self.padLeading + Self.markSide + Self.gap + Self.gap + Self.chevronSide + Self.padTrailing) * scale + texts
    }

    override var intrinsicContentSize: NSSize { NSSize(width: fittingWidth, height: height) }

    override func layout() {
        super.layout()
        let mid = bounds.height / 2
        var x = Self.padLeading * scale
        mark.frame = CGRect(x: x, y: (mid - mark.side / 2).rounded(), width: mark.side, height: mark.side)
        x += mark.side + Self.gap * scale
        let chevronSide = Self.chevronSide * scale + 2
        let end = bounds.width - Self.padTrailing * scale - chevronSide
        chevron.frame = CGRect(x: end, y: (mid - chevronSide / 2).rounded(), width: chevronSide, height: chevronSide)
        let room = max(0, end - Self.gap * scale - x)
        let detailSize = detail.naturalSize, titleSize = title.naturalSize
        let detailWidth = detail.stringValue.isEmpty ? 0 : min(ceil(detailSize.width), room / 2)
        let titleWidth = min(ceil(titleSize.width), max(0, room - (detailWidth > 0 ? detailWidth + Self.gap * scale : 0)))
        title.frame = CGRect(x: x, y: (mid - titleSize.height / 2).rounded(), width: titleWidth, height: ceil(titleSize.height))
        // The two texts share a baseline: the smaller one sits lower by half the difference of their heights.
        detail.frame = CGRect(x: x + titleWidth + Self.gap * scale, y: (mid - detailSize.height / 2 + 0.5).rounded(),
                              width: detailWidth, height: ceil(detailSize.height))
    }
}
