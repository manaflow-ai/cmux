import AppKit
import CmuxNextDesign

/// A toast at the bottom of the page that offers to bring the person's cookies over from another
/// browser: the browser's icon and one line, then Never for Chrome, Not now and Import (Leo 2026-11-08:
/// "i dont like this. 1. looks bad. 2. not glass. 3. talks about too much irrelevant shit"). It draws in
/// the dialog card's grammar (Lawrence 2026-11-09): the line in the title's weight, Never for Chrome a
/// quiet text button, Not now the dialogs' gray button and Import their filled primary.
///
/// Native AppKit on the window toasts' own glass, made where they make theirs
/// (``Glass/makeSurface(toastOf:cornerRadius:reduceTransparency:)``, on this same overlay host). It floats on
/// the window's overlay host above every pane, so it is drawn like every other toast and dialog, never as a
/// web page (Lawrence 2026-12-01, on a hint over a terminal: "is this a webview? if so we need to make it
/// native swift"); until then its line and answers were a transparent WebKit page that cost a WebContent
/// process and showed only after the page measured itself. It knows its size when made, so it shows at once at
/// its final height. It never takes focus (its window is never key; a click answers) and every answer closes
/// it. Under Reduce Transparency it is opaque (`OverlaySurfaceView`).
final class BrowserCookieImportCard: NSView {
    var onChoice: ((BrowserCookieImportChoice) -> Void)?
    /// The line wraps to a new height at a new width (a pane resize): the chrome places the card again.
    var onResize: (() -> Void)?
    /// Hidden while another tab of the pane shows; it shows again when this tab binds (`BrowserChromeTabSwitch`).
    weak var heldFor: BrowserChromeTabState?
    /// Off screen while its tab does not have the keyboard (``BrowserChromeTabState/hasKeyboard``): it
    /// floats on the window's overlay host, above every pane, so it must not show over the terminal,
    /// chat or Home the person is in (Lawrence 2026-11-07). Kept apart from `isHidden`, the pane's tab switch.
    var waitsForFocus = false
    /// It showed on its tab, with the keyboard there: from then on the tab losing the keyboard, or another tab
    /// showing, closes it for the launch instead of hiding it to come back (Leo 2026-11-22: "or maybe it just
    /// "appears" to close when you unfocus and then the thing reappears when you refocus ... it just needs a
    /// better lifecycle"). One offered before its tab had the keyboard still waits for it.
    var wasSeen = false
    /// Set while the close animation runs; a new offer then gets a new card.
    var isDismissing = false
    private(set) var offer: BrowserCookieImportOffer
    /// The card's material: glass, or opaque under Reduce Transparency.
    private(set) var glass: OverlaySurfaceView?
    /// The one line, in the title's weight.
    private(set) var titleLabel: ThemedLabel
    /// The browser's icon; nil for an offer with none.
    private(set) var iconView: NSImageView?
    /// The answers in reading order: Never for Chrome (when offered), Not now, Import.
    private(set) var answerButtons: [NSButton] = []
    private var choices: [ObjectIdentifier: BrowserCookieImportChoice] = [:]
    private let density = DensityBinding()
    private let reduceTransparency: ReduceTransparency
    /// The height of the last layout, so a new one tells the chrome.
    private var laidOutHeight: CGFloat = 0

    /// - Parameters:
    ///   - toastCenter: Whose toasts' glass the card draws on (the app's; tests pass their own).
    ///   - reduceTransparency: Glass or the opaque surface (tests pass their own).
    init(offer: BrowserCookieImportOffer, toastCenter: CmuxToastCenter = .shared, reduceTransparency: ReduceTransparency = .shared) {
        self.offer = offer
        self.reduceTransparency = reduceTransparency
        titleLabel = ThemedLabel(wrappingLabelWithString: offer.title)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        // The window toasts' own glass, made where they make theirs: it drew the floating panels' clear
        // Liquid Glass with no rim, a second glass beside the toasts' veil-tinted one (Leo 2026-11-24: "oh
        // yeah the import from chrome popup/toast is there too...with yet another kind of \"glass\"").
        // It floats on the overlay host, a clear window over the page's own window: its Liquid Glass bends
        // that page, as the dialog card's does (Lawrence 2026-11-09: "i need to be able to see liquid glass
        // effect"). The blur (macOS 14 and 15) samples the page behind the window; Reduce Transparency
        // keeps the opaque surface.
        let glass = Glass.makeSurface(toastOf: toastCenter, cornerRadius: Self.cornerRadius, reduceTransparency: reduceTransparency)
        addSubview(glass)
        self.glass = glass
        castShadow()
        let content = buildContent()
        content.translatesAutoresizingMaskIntoConstraints = false
        glass.contentView.addSubview(content)
        let padding = Self.padding
        NSLayoutConstraint.activate([
            glass.leadingAnchor.constraint(equalTo: leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: trailingAnchor),
            glass.topAnchor.constraint(equalTo: topAnchor),
            glass.bottomAnchor.constraint(equalTo: bottomAnchor),
            // The content sets the card's height: it is known when the card is made, so the card shows at once
            // at its final height.
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: padding),
            content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -padding),
            content.topAnchor.constraint(equalTo: topAnchor, constant: padding),
            content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -padding),
            density.bind(widthAnchor.constraint(lessThanOrEqualToConstant: 0)) { Self.maxWidth },
            // Preferred width: a pane narrower than it narrows the card.
            density.bind(widthAnchor.constraint(equalToConstant: 0).prioritized(.init(450))) { Self.maxWidth },
        ])
        density.start()
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(offer.title)
        setAccessibilityIdentifier("browser.cookieImportCard")
        applyColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The toast surface's radius.
    static var cornerRadius: CGFloat { SurfaceRole.toast.cornerRadius }
    /// Room for the line and the answers in English: wider than the browser's prompts
    /// (`BrowserMetrics.promptMaxWidth`), whose text wraps.
    static var maxWidth: CGFloat { Metrics.paletteWidth * 7 / 8 }
    /// The card's padding on every side, and the room between the icon and the line.
    static var padding: CGFloat { Metrics.space5 }
    static var iconGap: CGFloat { Metrics.space5 }
    /// The browser's icon: the app icon at a size it reads at.
    static var iconSide: CGFloat { (32 * Typography.userScale).rounded() }
    /// The most lines the line takes before it ends with an ellipsis.
    static let titleLines = 2

    /// The icon and the line on top, the answers on their own row under the line at the trailing edge, so the line
    /// never squeezes beside three buttons.
    private func buildContent() -> NSView {
        let ground = reduceTransparency
        titleLabel.font = Typography.cardTitle
        titleLabel.maximumNumberOfLines = Self.titleLines
        titleLabel.truncatesLastVisibleLine = true
        titleLabel.themeColor = { Palette.toastText(.primary, reduceTransparency: ground) }
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        titleLabel.setAccessibilityElement(false)  // the card reads it as its label
        let top = NSStackView(views: [titleLabel])
        top.orientation = .horizontal
        top.alignment = .centerY
        top.spacing = Self.iconGap
        if let image = offer.icons.first, image.size.width > 0, image.size.height > 0 {
            let icon = NSImageView(image: image)
            icon.imageScaling = .scaleProportionallyUpOrDown
            icon.translatesAutoresizingMaskIntoConstraints = false
            icon.widthAnchor.constraint(equalToConstant: Self.iconSide).isActive = true
            icon.heightAnchor.constraint(equalToConstant: Self.iconSide).isActive = true
            icon.setContentHuggingPriority(.required, for: .horizontal)
            icon.setContentCompressionResistancePriority(.required, for: .horizontal)
            icon.setAccessibilityElement(false)
            top.insertArrangedSubview(icon, at: 0)
            iconView = icon
        }

        var answers: [NSButton] = []
        if let never = offer.neverTitle {
            answers.append(CmuxToastButton(style: .quiet, title: never, target: self, action: #selector(answer(_:))))
            choices[ObjectIdentifier(answers[answers.count - 1])] = .never
        }
        let notNow = CmuxDialogButtonView(CmuxDialogButton(id: "notNow", title: offer.notNowTitle, role: .cancel), hint: nil,
                                          target: self, action: #selector(answer(_:)))
        choices[ObjectIdentifier(notNow)] = .notNow
        answers.append(notNow)
        let importButton = CmuxDialogButtonView(CmuxDialogButton(id: "import", title: offer.importTitle, role: .default), hint: nil,
                                                target: self, action: #selector(answer(_:)))
        choices[ObjectIdentifier(importButton)] = .importCookies
        answers.append(importButton)
        answerButtons = answers
        let row = NSStackView(views: answers)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = Metrics.space4

        let column = NSStackView(views: [top, row])
        column.orientation = .vertical
        column.alignment = .trailing
        column.spacing = Metrics.space4
        top.leadingAnchor.constraint(equalTo: column.leadingAnchor).isActive = true
        top.trailingAnchor.constraint(equalTo: column.trailingAnchor).isActive = true
        return column
    }

    @objc private func answer(_ sender: NSButton) {
        guard !isDismissing, let choice = choices[ObjectIdentifier(sender)] else { return }
        onChoice?(choice)
    }

    /// The card left the page for good.
    func retire() {
        onChoice = nil
        onResize = nil
    }

    /// The popups' one subtle shadow, on this view's layer behind the glass
    /// (the glass clips to its corners, so it cannot cast its own).
    private func castShadow() {
        wantsLayer = true
        let elevation = PopupStyle.elevation2
        layer?.masksToBounds = false
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = Float(elevation.alpha)
        layer?.shadowRadius = elevation.layerRadius
        layer?.shadowOffset = elevation.layerOffset()
    }

    override func layout() {
        super.layout()
        // The line wraps at the width it is given (a wrapping `ChromeLabel` follows its width): a new width can take a
        // new height, which the chrome places again.
        if laidOutHeight > 0, bounds.height != laidOutHeight { RunLoop.main.perform { [weak self] in self?.onResize?() } }
        laidOutHeight = bounds.height
        // CoreGraphics refuses a corner wider than half the rect.
        let radius = min(Self.cornerRadius, min(bounds.width, bounds.height) / 2)
        layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }

    override var mouseDownCanMoveWindow: Bool { false }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
    }

    private func applyColors() {
        performWithTheme { glass?.applyTheme() }
    }

    /// The card's lines and buttons as shown (tests, diagnostics).
    var shownText: [String] {
        [offer.title] + (offer.neverTitle.map { [$0] } ?? []) + [offer.notNowTitle, offer.importTitle]
    }
}
