import AppKit
import CmuxNextDesign

/// A toast at the bottom of the page that offers to bring the person's cookies over from another
/// browser: the browser's icon and one line, then Never for Chrome, Not now and Import (Leo 2026-11-08:
/// "i dont like this. 1. looks bad. 2. not glass. 3. talks about too much irrelevant stuff"). The line is in
/// the title's weight (Lawrence 2026-11-09); the answers are the window toasts' own buttons: Never for Chrome
/// quiet text, Not now on a faint fill and Import filled with the accent. They take the first click (the card's
/// window is never key) and light under the pointer, as every toast's do.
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
    private struct AnswerWidthKey: Equatable {
        let count: Int
        let spacing: CGFloat
        let userScale: CGFloat
    }

    private struct OrientationKey: Equatable {
        let width: CGFloat
        let padding: CGFloat
        let spacing: CGFloat
        let userScale: CGFloat
    }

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
    /// The answers' row: one row at the trailing edge, or stacked when the card is too narrow for it.
    private var answerRow: NSStackView?
    private var choices: [ObjectIdentifier: BrowserCookieImportChoice] = [:]
    private let density = DensityBinding()
    private let reduceTransparency: ReduceTransparency
    /// The height of the last layout, so a new one tells the chrome.
    private var laidOutHeight: CGFloat = 0
    private var shadowPathCache = ShadowPathCache()
    private var cachedAnswerRowWidth: (key: AnswerWidthKey, width: CGFloat)?
    private var appliedOrientationKey: OrientationKey?
    var measureAnswerButtonWidth: @MainActor (NSView) -> CGFloat = { $0.fittingSize.width }

    /// - Parameters:
    ///   - toastCenter: Whose toasts' glass the card draws on (the app's; tests pass their own).
    ///   - reduceTransparency: Glass or the opaque surface (tests pass their own).
    init(offer: BrowserCookieImportOffer, toastCenter: CmuxToastCenter = .shared, reduceTransparency: ReduceTransparency = .shared) {
        self.offer = offer
        // The text fits the ground it draws on: the toasts' solid hover surface (the default), else their glass.
        self.reduceTransparency = Glass.toastGround(of: toastCenter, reduceTransparency: reduceTransparency)
        titleLabel = ThemedLabel(wrappingLabelWithString: offer.title)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        // The window toasts' own surface, made where they make theirs: the shared hover surface (solid by default),
        // as the terminal's selection hint draws. It drew clear glass beside that dark hint until 2026-12-02, and
        // before that the floating panels' Liquid Glass with no rim (Leo 2026-11-24: "oh yeah the import from
        // chrome popup/toast is there too...with yet another kind of \"glass\""). A toast style or Debug Settings
        // pick that draws glass reaches the card too; the blur (macOS 14 and 15) samples the page behind the overlay
        // window, and Reduce Transparency keeps the opaque surface.
        let glass = Glass.makeSurface(toastOf: toastCenter, cornerRadius: Self.outerRadius, reduceTransparency: reduceTransparency)
        addSubview(glass)
        self.glass = glass
        // The padding follows the density, and the corner follows the padding.
        density.update { [weak glass] in glass?.cornerRadius = Self.outerRadius }
        castShadow()
        let content = buildContent()
        content.translatesAutoresizingMaskIntoConstraints = false
        glass.contentView.addSubview(content)
        NSLayoutConstraint.activate([
            glass.leadingAnchor.constraint(equalTo: leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: trailingAnchor),
            glass.topAnchor.constraint(equalTo: topAnchor),
            glass.bottomAnchor.constraint(equalTo: bottomAnchor),
            // The content sets the card's height: it is known when the card is made, so the card shows at once
            // at its final height.
            density.bind(content.leadingAnchor.constraint(equalTo: leadingAnchor)) { Self.padding },
            density.bind(content.trailingAnchor.constraint(equalTo: trailingAnchor)) { -Self.padding },
            density.bind(content.topAnchor.constraint(equalTo: topAnchor)) { Self.padding },
            density.bind(content.bottomAnchor.constraint(equalTo: bottomAnchor)) { -Self.padding },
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

    /// The card's corner, concentric with its answer buttons: their corner plus the card's padding (Lawrence
    /// 2026-11-15: "all dialogs needs concentric padding with buttons inside").
    static var outerRadius: CGFloat { Metrics.buttonContainer(padding: padding).outerRadius }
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
        density.update { [weak self] in self?.titleLabel.font = Typography.cardTitle }
        titleLabel.maximumNumberOfLines = Self.titleLines
        titleLabel.truncatesLastVisibleLine = true
        titleLabel.themeColor = { Palette.toastText(.primary, reduceTransparency: ground) }
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        titleLabel.setAccessibilityElement(false)  // the card reads it as its label
        let top = NSStackView(views: [titleLabel])
        top.orientation = .horizontal
        top.alignment = .centerY
        density.update { [weak top] in top?.spacing = Self.iconGap }
        if let image = offer.icons.first, image.size.width > 0, image.size.height > 0 {
            let icon = NSImageView(image: image)
            icon.imageScaling = .scaleProportionallyUpOrDown
            icon.translatesAutoresizingMaskIntoConstraints = false
            density.bind(icon.widthAnchor.constraint(equalToConstant: 0)) { Self.iconSide }.isActive = true
            density.bind(icon.heightAnchor.constraint(equalToConstant: 0)) { Self.iconSide }.isActive = true
            icon.setContentHuggingPriority(.required, for: .horizontal)
            icon.setContentCompressionResistancePriority(.required, for: .horizontal)
            icon.setAccessibilityElement(false)
            top.insertArrangedSubview(icon, at: 0)
            iconView = icon
        }

        var answers: [NSButton] = []
        func add(_ style: CmuxToastButton.Style, _ title: String, _ choice: BrowserCookieImportChoice, onFill: Bool = false) {
            let button = CmuxToastButton(style: style, title: title, target: self, action: #selector(answer(_:)))
            button.restsOnFill = onFill
            choices[ObjectIdentifier(button)] = choice
            answers.append(button)
        }
        if let never = offer.neverTitle { add(.quiet, never, .never) }
        add(.quiet, offer.notNowTitle, .notNow, onFill: true)
        add(.filled, offer.importTitle, .importCookies)
        answerButtons = answers
        let row = NSStackView(views: answers)
        row.orientation = .horizontal
        row.alignment = .centerY
        // As wide as its buttons, so the column puts it at the trailing edge: above the column's own hugging (250),
        // which stretched it to the card's width and left the answers at the leading edge. Not required: a row too
        // wide for the card gives way, then stacks (`layout()`).
        row.setHuggingPriority(Self.rowHugging(.horizontal), for: .horizontal)
        density.update { [weak row] in row?.spacing = Metrics.space4 }
        answerRow = row

        let column = NSStackView(views: [top, row])
        column.orientation = .vertical
        column.alignment = .trailing
        density.update { [weak column] in column?.spacing = Metrics.space4 }
        top.leadingAnchor.constraint(equalTo: column.leadingAnchor).isActive = true
        top.trailingAnchor.constraint(equalTo: column.trailingAnchor).isActive = true
        return column
    }

    /// The answer row's hugging across the card: one row hugs its buttons; stacked, each button keeps its own width
    /// at the trailing edge (a high hugging across a vertical stack stretches every button to the widest).
    private static func rowHugging(_ orientation: NSUserInterfaceLayoutOrientation) -> NSLayoutConstraint.Priority {
        orientation == .horizontal ? .defaultHigh : .defaultLow
    }

    @objc private func answer(_ sender: NSButton) {
        guard !isDismissing, let choice = choices[ObjectIdentifier(sender)] else { return }
        onChoice?(choice)
    }

    /// The card left the page for good. Its answer handler stays: a card moved with its tab to another pane hands it
    /// to the card made there (`BrowserChromeTabState.restoreCookieOffer`).
    func retire() {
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

    private func oneRowAnswerWidth(for answerRow: NSStackView, userScale: CGFloat) -> CGFloat {
        let key = AnswerWidthKey(count: answerRow.arrangedSubviews.count, spacing: answerRow.spacing, userScale: userScale)
        if let cached = cachedAnswerRowWidth, cached.key == key { return cached.width }
        let width = answerRow.arrangedSubviews.reduce(0) { $0 + measureAnswerButtonWidth($1) }
            + answerRow.spacing * CGFloat(max(answerRow.arrangedSubviews.count - 1, 0))
        cachedAnswerRowWidth = (key, width)
        return width
    }

    override func layout() {
        super.layout()
        // The answers stay one row at the trailing edge while it fits; in a narrow pane or with longer labels they
        // stack, trailing, so no title is cut and nothing spills past the glass.
        if let answerRow, bounds.width > 0 {
            let padding = Self.padding
            let userScale = Typography.userScale
            let key = OrientationKey(width: bounds.width, padding: padding, spacing: answerRow.spacing, userScale: userScale)
            if appliedOrientationKey != key {
                appliedOrientationKey = key
                let oneRow = oneRowAnswerWidth(for: answerRow, userScale: userScale)
                let orientation: NSUserInterfaceLayoutOrientation = oneRow > bounds.width - padding * 2 ? .vertical : .horizontal
                if answerRow.orientation != orientation {
                    answerRow.orientation = orientation
                    answerRow.alignment = orientation == .vertical ? .trailing : .centerY
                    answerRow.setHuggingPriority(Self.rowHugging(orientation), for: .horizontal)
                    super.layout()
                }
            }
        }
        // The line wraps at the width it is given (a wrapping `ChromeLabel` follows its width): a new width can take a
        // new height, which the chrome places again.
        if laidOutHeight > 0, bounds.height != laidOutHeight { RunLoop.main.perform { [weak self] in self?.onResize?() } }
        laidOutHeight = bounds.height
        if let layer { shadowPathCache.update(layer: layer, active: true, rect: bounds, cornerRadius: Self.outerRadius) }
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
