import AppKit
import CmuxNextBrowserCore
import CmuxNextDesign
import CmuxNextIcons
import CmuxNextWakeups

/// The zoom bubble as Chrome 156 draws it (chrome/browser/ui/views/location_bar/zoom_bubble_view.cc; measured on
/// Chrome 156.0.8078.80, lane R reference `B-zoom-bubble`, 2x): under the omnibox's trailing end, a 262 x 48 card
/// with the level ("110%"), Zoom Out, Zoom In and an outlined Reset pill. No shadow (none in the capture).
///
/// It closes by itself 1.5 s after a zoom key (`kBubbleCloseDelayDefault`), 5 s after its own buttons
/// (`kBubbleCloseDelayLong`), never while the pointer is on it, and on a click anywhere else.
final class ZoomBubbleView: NSView {
    /// Chrome's numbers, in points (the reference is 2x: px / 2).
    enum Chrome {
        static let height: CGFloat = 48
        /// The width with Reset at its English width (measured 524 px); another Reset width grows it.
        static let width: CGFloat = 262
        /// `kDialogRadius` (MediumSmall).
        static let cornerRadius: CGFloat = 12 // radius-allow: Chrome's bubble corner (kDialogRadius)
        /// The level's text starts here (INSETS_TOAST 16; measured ink at 17).
        static let labelLeading: CGFloat = 16
        static let fontSize: CGFloat = 13
        /// Zoom Out and Zoom In: 20 pt glyphs in 24 pt circles (`kZoomButtonHighlightRadius` 12), centers measured
        /// from the right edge.
        static let buttonSize: CGFloat = 24
        static let iconSize: CGFloat = 20
        static let zoomOutCenterTrailing: CGFloat = 140.25
        static let zoomInCenterTrailing: CGFloat = 108.25
        /// Reset: an outlined pill, 24 tall, its text 16 in from each side, 17 from the bubble's right edge.
        static let resetHeight: CGFloat = 24
        static let resetPadding: CGFloat = 16
        static let resetTrailing: CGFloat = 17
        static let resetWidth: CGFloat = 66
        /// The narrowest bubble whose level, - and + still fit: a narrower page shows the toast instead.
        static let minimumWidth: CGFloat = zoomOutCenterTrailing + buttonSize / 2 + labelLeading + 40
        /// `kBubbleCloseDelayDefault` and `kBubbleCloseDelayLong`.
        static let shortDelay: Duration = .milliseconds(1500)
        static let longDelay: Duration = .seconds(5)
    }

    /// How the bubble opened: by a zoom key (closes after the short delay), by its own button (the long one), or by
    /// a click on the omnibox's zoom icon (stays until a click elsewhere).
    enum Reason {
        case automatic
        case ownButton
        case userGesture
    }

    /// Zooms the page (the chrome's zoom path without showing the bubble again).
    var onZoom: ((BrowserChromeCommand) -> Void)?
    /// The bubble closed (its timer, a click elsewhere).
    var onClose: (() -> Void)?

    private let surface = ChromeBubbleSurfaceView()
    private let label = ChromeLabel(labelWithString: "")
    let zoomOutButton: ChromeImageButton
    let zoomInButton: ChromeImageButton
    let resetButton = ZoomResetButton()
    private let autoClose = DemandTimer(owner: "Browser.zoomBubble")
    private var hovering = false
    private var pendingDelay: Duration?
    private var tracking: NSTrackingArea?
    private var clickMonitor: Any?
    /// Follows the shown tab's level while the bubble shows.
    private var zoomLoop: ObservationLoop?

    override init(frame: NSRect) {
        zoomOutButton = ChromeImageButton(icon: .actionRemoveLine, style: .solid, size: Chrome.iconSize, label: Strings.zoomOut,
                                         id: "cmux.browser.zoomBubble.zoomOut")
        zoomInButton = ChromeImageButton(icon: .actionAdd, style: .solid, size: Chrome.iconSize, label: Strings.zoomIn,
                                        id: "cmux.browser.zoomBubble.zoomIn")
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        surface.cornerRadius = Chrome.cornerRadius // concentric-allow: Chrome 156's measured zoom bubble corner (kDialogRadius 12); concentric with its round buttons and Reset pill would make it a capsule, which Chrome's is not
        surface.elevation = 0
        surface.fill = { BrowserMaterial.current.surface.nsColor }
        addSubview(surface)
        label.font = Typography.system(.default, size: Chrome.fontSize, weight: .regular)
        label.setAccessibilityIdentifier("cmux.browser.zoomBubble.level")
        addSubview(label)
        for (button, action) in [(zoomOutButton, #selector(zoomOutClicked)), (zoomInButton, #selector(zoomInClicked)),
                                 (resetButton as NSButton, #selector(resetClicked))] {
            button.target = self
            button.action = action
            addSubview(button)
        }
        resetButton.setAccessibilityIdentifier("cmux.browser.zoomBubble.reset")
        // Chrome's width, grown by a longer Reset title. Below the page's bounds (BrowserPageBars): a pane narrower
        // than the bubble narrows it instead of breaking a constraint.
        let width = widthAnchor.constraint(equalToConstant: Chrome.width + resetWidth - Chrome.resetWidth)
        width.priority = NSLayoutConstraint.Priority(740)
        NSLayoutConstraint.activate([heightAnchor.constraint(equalToConstant: Chrome.height), width])
    }

    /// Reset's width: Chrome's measured 66, or its title plus 16 a side when the title is longer.
    private var resetWidth: CGFloat { max(Chrome.resetWidth, ceil(resetButton.titleWidth) + Chrome.resetPadding * 2) }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    /// The level as it reads ("110%").
    var levelText: String { label.stringValue }

    /// Shows `tab`'s level, follows it while open, and (re)starts the close timer for `reason`.
    func show(following tab: any BrowserTab, reason: Reason) {
        update(zoom: tab.state.zoom)
        zoomLoop?.cancel()
        zoomLoop = ObservationLoop { [weak self, weak tab] in
            guard let tab else { return }
            self?.update(zoom: tab.state.zoom)
        }
        switch reason {
        case .automatic: arm(Chrome.shortDelay)
        case .ownButton: arm(Chrome.longDelay)
        case .userGesture: arm(nil)
        }
        startClickMonitor()
    }

    /// The page's level changed while the bubble shows.
    func update(zoom: Double) {
        let text = Self.percentText(zoom)
        if label.stringValue != text {
            label.stringValue = text
            setAccessibilityValue(text)
            needsLayout = true
        }
    }

    /// Chrome's level text (`IDS_ZOOM_PERCENT`, "$1%" in English): the locale's percent format ("110 %" in French).
    static func percentText(_ zoom: Double) -> String {
        (Double(BrowserZoom.percent(zoom)) / 100).formatted(.percent.precision(.fractionLength(0)))
    }

    /// Stops the timer and the click watch (the chrome hides the bubble).
    func stop() {
        // A hidden bubble gets no mouseExited: the next show starts with the pointer off it.
        hovering = false
        zoomLoop?.cancel()
        zoomLoop = nil
        autoClose.cancel()
        pendingDelay = nil
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        clickMonitor = nil
    }

    private func arm(_ delay: Duration?) {
        pendingDelay = delay
        autoClose.cancel()
        guard let delay, !hovering else { return }
        autoClose.schedule(after: delay) { @MainActor [weak self] in
            guard let self, !self.hovering else { return }
            self.close()
        }
    }

    private func close() {
        stop()
        onClose?()
    }

    /// A click anywhere outside the bubble closes it (Chrome closes a bubble when it loses activation).
    private func startClickMonitor() {
        guard clickMonitor == nil else { return }
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            guard let self, !self.isHidden else { return event }
            let inside = event.window === self.window && self.bounds.contains(self.convert(event.locationInWindow, from: nil))
            if !inside { self.close() }
            return event
        }
    }

    @objc private func zoomOutClicked() { onZoom?(.zoomOut); arm(Chrome.longDelay) }
    @objc private func zoomInClicked() { onZoom?(.zoomIn); arm(Chrome.longDelay) }
    @objc private func resetClicked() { onZoom?(.resetZoom); arm(Chrome.longDelay) }

    // MARK: Pointer

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    /// The pointer on the bubble holds it open; leaving starts its delay again (Chrome's `LocationBarBubbleDelegateView`).
    override func mouseEntered(with event: NSEvent) {
        hovering = true
        autoClose.cancel()
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        arm(pendingDelay)
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        surface.frame = bounds
        let midY = bounds.midY
        let right = bounds.maxX
        let resetWidth = resetWidth
        resetButton.frame = CGRect(x: right - Chrome.resetTrailing - resetWidth, y: midY - Chrome.resetHeight / 2,
                                   width: resetWidth, height: Chrome.resetHeight)
        let shift = resetWidth - Chrome.resetWidth
        for (button, centerTrailing) in [(zoomOutButton, Chrome.zoomOutCenterTrailing), (zoomInButton, Chrome.zoomInCenterTrailing)] {
            let center = right - centerTrailing - shift
            button.frame = CGRect(x: center - Chrome.buttonSize / 2, y: midY - Chrome.buttonSize / 2,
                                  width: Chrome.buttonSize, height: Chrome.buttonSize)
        }
        let size = label.intrinsicContentSize
        label.frame = CGRect(x: Chrome.labelLeading, y: (midY - size.height / 2).rounded(),
                             width: max(0, zoomOutButton.frame.minX - Chrome.labelLeading), height: ceil(size.height))
    }

    // MARK: Theme

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
        // Taken out of its window (a reparent, the pane closing): it closes, so it never comes back shown with no
        // timer and no outside-click close.
        if window == nil, !isHidden { close() }
    }

    private func applyColors() {
        performWithTheme { label.textColor = BrowserMaterial.current.onSurface.nsColor }
        surface.applyColors()
        zoomOutButton.applyColors()
        zoomInButton.applyColors()
        resetButton.applyColors()
    }
}

/// Chrome's Reset: an `MdTextButton` in the tonal style of a bubble's secondary action: a pill with a 1 pt tonal
/// outline, its title medium in the primary colour (measured #0A57D0 on #A8C7FA light, #A8C7FA on #047DB7 dark).
final class ZoomResetButton: ClickableButton {
    private var hovering = false {
        didSet { if hovering != oldValue { applyColors() } }
    }
    private var tracking: NSTrackingArea?

    init() {
        super.init(frame: .zero)
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = ZoomBubbleView.Chrome.resetHeight / 2 // radius-allow: Chrome's pill text button (kButtonRadius Full)
        layer?.borderWidth = 1
        title = Strings.zoomReset
        setAccessibilityLabel(Strings.zoomReset)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private var titleFont: NSFont { Typography.system(.default, size: ZoomBubbleView.Chrome.fontSize, weight: TypeScale.emphasis) }

    /// The title's width at Chrome's font.
    var titleWidth: CGFloat { (title as NSString).size(withAttributes: [.font: titleFont]).width }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func highlight(_ flag: Bool) {
        super.highlight(flag)
        applyColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
    }

    func applyColors() {
        performWithTheme {
            let material = BrowserMaterial.current
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            attributedTitle = NSAttributedString(string: title, attributes: [
                .font: titleFont, .foregroundColor: material.primary.nsColor, .paragraphStyle: paragraph,
            ])
            // kColorSysTonalOutline (the results button border is the same id).
            layer?.borderColor = material.resultsButtonBorder.cgColor
            let fill: NSColor? = isHighlighted ? material.toolbarInkDropRipple.nsColor
                : (hovering ? material.toolbarInkDropHover.nsColor : nil)
            layer?.backgroundColor = fill?.cgColor
        }
    }
}
