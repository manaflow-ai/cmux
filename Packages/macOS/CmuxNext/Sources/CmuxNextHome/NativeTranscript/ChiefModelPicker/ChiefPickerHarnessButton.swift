import AppKit
import CmuxNextDesign

/// One harness in a model picker, in the look its design gives it: a 32 pt icon in the lens's rail, a capsule in
/// the Spotlight row, a segment in the Control Center bar, or a status card in the Inspector. A harness that is not
/// signed in on this Mac shows a hollow status dot (and, on a card, says so); it can still be picked.
final class ChiefPickerHarnessButton: NSView {
    enum Look { case rail, pill, segment, card }

    let harnessID: String
    let look: Look
    private let mark = NSImageView()
    private let title = ChromeLabel(labelWithString: "")
    private let status = ChromeLabel(labelWithString: "")
    private let source = ChromeLabel(labelWithString: "")
    private let endpoint = ChromeLabel(labelWithString: "")
    private let dot = CALayer()
    private var ink = HomeChiefOnboardingInk.dark
    private var account: HomeChiefOnboardingEngine.Account?
    private var isHovered = false { didSet { if isHovered != oldValue { paint() } } }
    var isOn = false { didSet { if isOn != oldValue { paint(); setAccessibilitySelected(isOn) } } }
    var radius: CGFloat = 8 { didSet { layer?.cornerRadius = radius } }
    var onClick: () -> Void = {}

    init(harness: HomeChiefOnboardingEngine.Harness, look: Look) {
        harnessID = harness.id
        self.look = look
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = radius
        mark.imageScaling = .scaleProportionallyDown
        title.stringValue = harness.title
        title.lineBreakMode = .byTruncatingTail
        for label in [title, status, source, endpoint] {
            label.isSelectable = false
            label.setAccessibilityElement(false)
            label.lineBreakMode = .byTruncatingTail
        }
        title.font = .systemFont(ofSize: look == .card ? TypeScale.Base.body : TypeScale.Base.detail,
                                 weight: look == .card ? TypeScale.emphasis : .medium)
        for label in [status, source, endpoint] { label.font = .systemFont(ofSize: TypeScale.Base.caption) }
        addSubview(mark)
        if look != .rail { addSubview(title) }
        if look == .card { for label in [status, source, endpoint] { addSubview(label) } }
        layer?.addSublayer(dot)
        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel(harness.title)
        toolTip = look == .rail ? harness.title : nil
    }

    required init?(coder: NSCoder) { nil }

    nonisolated override var isFlipped: Bool { true }

    /// The harness's sign-in on this Mac (nil: the check has not said).
    func show(account: HomeChiefOnboardingEngine.Account?) {
        self.account = account
        status.stringValue = account.map { $0.ready ? HomeChiefOnboardingStrings.ready
            : $0.installed ? HomeChiefOnboardingStrings.notSignedIn : HomeChiefOnboardingStrings.notInstalled } ?? ""
        source.stringValue = account?.authSource ?? ""
        endpoint.stringValue = account?.endpoint ?? ""
        setAccessibilityValue(status.stringValue)
        if look == .rail, let account {
            toolTip = [title.stringValue, account.authSource, account.endpoint].compactMap { $0 }.joined(separator: "\n")
        }
        paint()
        needsLayout = true
    }

    func applyInk(_ ink: HomeChiefOnboardingInk) { // theme-scoped
        self.ink = ink
        mark.image = HomeChiefHarnessMark.image(for: harnessID, side: markSide, dark: ink.isDark)
        paint()
    }

    private var markSide: CGFloat {
        switch look {
        case .rail: 18
        case .pill, .segment: 14
        case .card: 18
        }
    }

    private func paint() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let fill: NSColor = switch look {
        case .segment: isOn ? ink.raised : isHovered ? ink.hover : .clear
        case .rail, .pill, .card: isOn ? ink.selection : isHovered ? ink.hover : look == .card ? ink.inset : .clear
        }
        layer?.backgroundColor = fill.cgColor
        layer?.borderWidth = look == .card || look == .pill ? 1 / max(1, window?.backingScaleFactor ?? 2) : 0
        layer?.borderColor = (isOn ? ink.ring : ink.separator).cgColor
        mark.contentTintColor = ink.text
        title.textColor = isOn || look == .card ? ink.text : ink.secondary
        status.textColor = account?.ready == true ? ink.freeText : ink.secondary
        source.textColor = ink.secondary
        endpoint.textColor = ink.tertiary
        // The status dot: filled green when signed in, a hollow ring when not, none before the check answers.
        let ready = account?.ready == true
        dot.isHidden = account == nil || look == .segment
        dot.backgroundColor = ready ? ink.switchOn.cgColor : NSColor.clear.cgColor
        dot.borderColor = ready ? NSColor.clear.cgColor : ink.tertiary.cgColor
        dot.borderWidth = ready ? 0 : 1
    }

    var fittingWidth: CGFloat {
        switch look {
        case .rail: 32
        case .pill: 10 + markSide + 6 + ceil(title.naturalSize.width) + 8 + 6 + 10
        case .segment: 8 + markSide + 5 + ceil(title.naturalSize.width) + 8
        case .card: 200
        }
    }

    override func layout() {
        super.layout()
        let side = markSide
        let dotSide: CGFloat = 6
        switch look {
        case .rail:
            mark.frame = CGRect(x: (bounds.width - side) / 2, y: (bounds.height - side) / 2, width: side, height: side)
            dot.frame = CGRect(x: bounds.width - dotSide - 3, y: bounds.height - dotSide - 3, width: dotSide, height: dotSide)
        case .pill, .segment:
            let x0: CGFloat = look == .pill ? 10 : 8
            mark.frame = CGRect(x: x0, y: (bounds.height - side) / 2, width: side, height: side)
            let size = title.naturalSize
            let titleX = x0 + side + (look == .pill ? 6 : 5)
            let trailing = look == .pill ? 10 + dotSide + 8 : 8
            title.frame = CGRect(x: titleX, y: (bounds.height - size.height) / 2, width: max(0, min(ceil(size.width), bounds.width - titleX - trailing)),
                                 height: size.height)
            dot.frame = CGRect(x: bounds.width - 10 - dotSide, y: (bounds.height - dotSide) / 2, width: dotSide, height: dotSide)
        case .card:
            let pad: CGFloat = 10
            mark.frame = CGRect(x: pad, y: pad, width: side, height: side)
            let x = pad + side + 8, width = max(0, bounds.width - x - pad - dotSide - 6)
            var y = pad - 1
            for label in [title, status, source, endpoint] where !label.stringValue.isEmpty {
                let height = ceil(label.naturalSize.height)
                label.frame = CGRect(x: x, y: y, width: width, height: height)
                y += height + (label === title ? 1 : 0)
            }
            dot.frame = CGRect(x: bounds.width - pad - dotSide, y: pad + 6, width: dotSide, height: dotSide)
        }
        dot.cornerRadius = dotSide / 2 // radius-allow: the sign-in status dot is a circle, not a button corner
    }

    /// The card's height for its lines.
    var cardHeight: CGFloat {
        let lines = [title, status, source, endpoint].filter { !$0.stringValue.isEmpty }
        return 18 + lines.reduce(0) { $0 + ceil($1.naturalSize.height) } + 1
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        paint()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick() }
    }

    override func accessibilityPerformPress() -> Bool {
        onClick()
        return true
    }
}
