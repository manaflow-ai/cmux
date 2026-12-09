import AppKit
import CmuxNextDesign

/// One of the person's own coding agents on a Mac with none connected: its mark and name, the model Chief would run
/// on it ("Opus 5.5"), and one button that names exactly what it needs: "Install" where the tool is not on this Mac,
/// "Sign in" where it is installed and signed out. A row of ``HomeChiefAgentOffers``.
final class HomeChiefAgentOffer: NSView {
    let harness: String
    private let mark = NSImageView()
    private let title = ChromeLabel(labelWithString: "")
    private let detail = ChromeLabel(labelWithString: "")
    let button = HomeChiefOnboardingButton(style: .secondary, title: "")
    private var scale: CGFloat = 1
    private var dark = true
    /// Whether the tool is on this Mac (the button says Sign in), else Install.
    private(set) var installed = false

    static let height: CGFloat = 44
    static let padLeading: CGFloat = 16
    static let markSide: CGFloat = 16
    static let gap: CGFloat = 10
    /// Where the row's text starts, and its separator with it.
    static let textX: CGFloat = padLeading + markSide + gap

    init(harness: String) {
        self.harness = harness
        super.init(frame: .zero)
        mark.imageScaling = .scaleProportionallyDown
        title.stringValue = HomeChiefOnboardingStrings.product(harness)
        detail.stringValue = HomeChiefOnboardingStrings.preferredModel(harness)
        for label in [title, detail] {
            label.isSelectable = false
            label.lineBreakMode = .byTruncatingTail
            label.setAccessibilityElement(false)
        }
        for view in [mark, title, detail, button] as [NSView] { addSubview(view) }
        show(installed: false)
        applyScale(1)
    }

    required init?(coder: NSCoder) { nil }

    nonisolated override var isFlipped: Bool { true }

    var height: CGFloat { Self.height * scale }

    /// What the check found: the button names what the harness needs.
    func show(installed: Bool) {
        self.installed = installed
        button.title = installed ? HomeChiefOnboardingStrings.signInShort : HomeChiefOnboardingStrings.install
        button.setAccessibilityLabel(HomeChiefOnboardingStrings.signIn(harness, installed: installed))
        needsLayout = true
    }

    func applyScale(_ scale: CGFloat) {
        self.scale = scale
        title.font = .systemFont(ofSize: TypeScale.Base.body * scale, weight: TypeScale.emphasis)
        detail.font = .systemFont(ofSize: TypeScale.Base.detail * scale)
        button.applyScale(scale)
        mark.image = HomeChiefHarnessMark.image(for: harness, side: Self.markSide * scale, dark: dark)
        needsLayout = true
    }

    func applyInk(_ ink: HomeChiefOnboardingInk) { // theme-scoped
        dark = ink.isDark
        mark.image = HomeChiefHarnessMark.image(for: harness, side: Self.markSide * scale, dark: dark)
        mark.contentTintColor = ink.text
        title.textColor = ink.text
        detail.textColor = ink.secondary
        button.applyInk(.init(text: ink.text, hoverText: ink.text, fill: ink.insetStrong, hoverFill: ink.selection, pressedFill: ink.selection,
                              border: ink.separatorStrong))
    }

    override func layout() {
        super.layout()
        let mid = bounds.height / 2
        // The button sits as far from the row's end as from its top and bottom: its capsule is concentric with the
        // list's corner.
        let inset = ((bounds.height - button.height) / 2).rounded()
        let buttonWidth = button.fittingWidth
        button.frame = CGRect(x: bounds.width - inset - buttonWidth, y: inset, width: buttonWidth, height: button.height)
        let side = Self.markSide * scale
        mark.frame = CGRect(x: Self.padLeading * scale, y: (mid - side / 2).rounded(), width: side, height: side)
        let textX = Self.textX * scale
        let room = max(0, button.frame.minX - 12 * scale - textX)
        let titleSize = title.naturalSize, detailSize = detail.naturalSize
        let titleWidth = min(ceil(titleSize.width), room)
        title.frame = CGRect(x: textX, y: (mid - titleSize.height / 2).rounded(), width: titleWidth, height: ceil(titleSize.height))
        let detailWidth = min(ceil(detailSize.width), max(0, room - titleWidth - 8 * scale))
        detail.isHidden = detailWidth < 24 * scale
        detail.frame = CGRect(x: textX + titleWidth + 8 * scale, y: (mid - detailSize.height / 2 + 0.5).rounded(), width: detailWidth,
                              height: ceil(detailSize.height))
    }
}

/// The person's own coding agents under the Particle-1 option: Claude Code, Antigravity and Codex in the startup
/// check's order, as one quiet inset list with a hairline between rows (from where the text starts, as a Settings
/// list draws it). Not glass: the Particle-1 capsule over it is the one glass surface.
final class HomeChiefAgentOffers: NSView {
    /// A row's button: the harness, and whether it needs a sign-in (true) or an install (false).
    var onConnect: (_ harness: String, _ installed: Bool) -> Void = { _, _ in }
    let rows: [HomeChiefAgentOffer]
    private let lines: [NSView]
    private var scale: CGFloat = 1

    /// The list's corner: a row's button is a capsule 7.5 points in, so 22.
    private static let radius: CGFloat = 22

    init(harnesses: [String]) {
        rows = harnesses.map { HomeChiefAgentOffer(harness: $0) }
        lines = harnesses.dropFirst().map { _ in NSView() }
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        for row in rows {
            row.button.onClick = { [weak self, weak row] in
                guard let self, let row else { return }
                onConnect(row.harness, row.installed)
            }
            addSubview(row)
        }
        for line in lines {
            line.wantsLayer = true
            addSubview(line)
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.list)
        setAccessibilityLabel(HomeChiefOnboardingStrings.connectYourOwn)
        applyScale(1)
    }

    required init?(coder: NSCoder) { nil }

    nonisolated override var isFlipped: Bool { true }

    /// The row buttons, in order (the card's keyboard stops).
    var buttons: [NSView] { rows.map(\.button) }

    /// What the check found for each harness: installed (Sign in) or not (Install).
    func show(installed: (String) -> Bool) {
        for row in rows { row.show(installed: installed(row.harness)) }
    }

    func applyScale(_ scale: CGFloat) {
        self.scale = scale
        layer?.cornerRadius = Self.radius * scale // radius-allow: concentric with a row's capsule button, 7.5 points in
        for row in rows { row.applyScale(scale) }
        needsLayout = true
    }

    func applyInk(_ ink: HomeChiefOnboardingInk) { // theme-scoped
        layer?.backgroundColor = ink.inset.cgColor
        layer?.borderColor = ink.separator.cgColor
        layer?.borderWidth = hairline
        for row in rows { row.applyInk(ink) }
        for line in lines { line.layer?.backgroundColor = ink.separator.cgColor }
    }

    private var hairline: CGFloat { 1 / max(1, window?.backingScaleFactor ?? 2) }

    var height: CGFloat { rows.reduce(0) { $0 + $1.height } }

    override func layout() {
        super.layout()
        var y: CGFloat = 0
        for row in rows {
            row.frame = CGRect(x: 0, y: y, width: bounds.width, height: row.height)
            y += row.height
        }
        let x = HomeChiefAgentOffer.textX * scale
        for (line, row) in zip(lines, rows.dropFirst()) {
            line.frame = CGRect(x: x, y: row.frame.minY, width: max(0, bounds.width - x), height: hairline)
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        layer?.borderWidth = hairline
        needsLayout = true
    }
}
