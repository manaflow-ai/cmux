import AppKit
import CmuxNextDesign
import CmuxNextHomeModel

/// The Home split's chat column: the page's chat (`content`, filling the column) with the Chats
/// button (shows or folds the conversation list) and the chat's compose button over its top-left
/// at every list width, as in Messages (compose hides only while the New Message page is on
/// screen). The buttons are the content's siblings, so a conversation or the New Message page the
/// page adds to `content` never covers them.
final class HomeChatColumnView: NSView, WindowControlsAvoiding {
    let content: NSView
    let compose: HomeChatComposeButton
    let chats: HomeChatListButton
    /// The Chats button's left inset from the column's edge: Messages' compose sits 8 pt right of
    /// its list's edge (the user, 2026-11-23: "make spacing here aligned (imessage sidebar +
    /// imessage compose button)").
    static let composeInset: CGFloat = 8
    /// The gap between Chats and compose, and between the traffic lights (with the titlebar
    /// accessory after them) and Chats: macOS 26's gap between two separate glass toolbar items
    /// (8 pt in both its regular and compact toolbars).
    static let buttonGap: CGFloat = 8
    /// The buttons' centre's distance from the top with no traffic lights (full screen): the
    /// middle of the list header's row (`HomeSidebarHeaderLayout.band`).
    static let composeCenterY: CGFloat = HomeSidebarHeaderLayout.band / 2

    init(content: NSView, compose: HomeChatComposeButton, chats: HomeChatListButton = HomeChatListButton()) {
        self.content = content
        self.compose = compose
        self.chats = chats
        super.init(frame: content.frame)
        content.frame = bounds
        content.autoresizingMask = [.width, .height]
        addSubview(content)
        addSubview(chats)
        compose.isHidden = true
        addSubview(compose)
        // Debug Settings > Home > Chief frame: the frame's header over the chat and the card under it.
        wantsLayer = true
        cardBack.wantsLayer = true
        cardBack.isHidden = true
        addSubview(cardBack, positioned: .below, relativeTo: content)
        bar.isHidden = true
        addSubview(bar, positioned: .above, relativeTo: content)
    }

    // MARK: Chief frame (Debug Settings > Home > Chief frame, Aziz 2026-12-17, a design prototype)

    /// The frame's own header (every frame but Messages), on the traffic lights' line.
    let bar = HomeFrameBar()
    /// Canvas: the opaque card under the chat, with its shadow (the chat's own layer clips it).
    let cardBack = NSView()
    /// The frame on screen (`HomeSidebarSplitView` follows the Debug Settings choice).
    private(set) var frameChoice: HomeFrameChoice = .messages
    /// What the header shows for the chat on screen (`HomeSidebarSplitView.frameTitle`).
    var titleSource: () -> HomeFrameTitle? = { nil }
    /// Canvas: the chat card's inset from the column's edges and its corner radius.
    static let cardInset: CGFloat = 8
    static let cardRadius: CGFloat = 12

    func applyFrame(_ choice: HomeFrameChoice) {
        frameChoice = choice
        bar.apply(choice)
        updateButtonVisibility()
        applyFrameColors()
        needsLayout = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyFrameColors()
    }

    /// The page, the chat card and its edge in the frame's colours (Canvas only; the others draw none).
    func applyFrameColors() {
        let canvas = frameChoice == .canvas
        let dark = themeTokens.isDark
        let base = performWithTheme { Palette.windowBackground }.withAlphaComponent(1)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        layer?.backgroundColor = canvas ? HomeFrameColors.canvas(base, dark: dark).cgColor : nil
        content.wantsLayer = true
        if let layer = content.layer {
            layer.cornerRadius = canvas ? Self.cardRadius : 0 // radius-allow: the chat card, a large surface
            layer.cornerCurve = .continuous
            layer.masksToBounds = canvas
            layer.borderWidth = canvas ? 1 / max(1, window?.backingScaleFactor ?? 2) : 0
            layer.borderColor = HomeFrameColors.edge(base, dark: dark).cgColor
        }
        if let layer = cardBack.layer {
            layer.cornerRadius = Self.cardRadius // radius-allow: the chat card, a large surface
            layer.cornerCurve = .continuous
            layer.backgroundColor = base.cgColor
            layer.shadowColor = NSColor.black.cgColor
            layer.shadowOpacity = dark ? 0.5 : 0.1
            layer.shadowRadius = dark ? 10 : 8
            layer.shadowOffset = CGSize(width: 0, height: -2)
        }
        CATransaction.commit()
        bar.applyColors()
    }

    /// The traffic lights' line from the column's top (else, in full screen, the header band's middle).
    private var lineFromTop: CGFloat {
        windowControls.row.map { (bounds.height - $0.midY).rounded() } ?? Self.composeCenterY
    }

    /// Places the frame's header, the chat (under the header, or as Canvas's card) and the title.
    private func placeFrame() {
        guard frameChoice != .messages else {
            if content.frame != bounds { content.frame = bounds }
            return
        }
        let line = lineFromTop
        let barHeight = (frameChoice == .canvas ? line * 2 + 12 : max(36, line * 2)).rounded()
        bar.lineFromTop = line
        bar.frame = NSRect(x: 0, y: bounds.height - barHeight, width: bounds.width, height: barHeight)
        let buttonsEnd = [chats as NSView, compose].filter { !$0.isHidden }.map(\.frame.maxX).max()
        bar.leadingX = buttonsEnd.map { $0 + 10 } ?? windowControls.over.map { $0.maxX + 10 } ?? 14
        let chat: NSRect
        if frameChoice == .canvas {
            let inset = Self.cardInset
            chat = NSRect(x: inset, y: inset, width: max(0, bounds.width - 2 * inset), height: max(0, bounds.height - barHeight - inset))
        } else {
            chat = NSRect(x: 0, y: 0, width: bounds.width, height: max(0, bounds.height - barHeight))
        }
        if content.frame != chat { content.frame = chat }
        cardBack.frame = chat
        if let layer = cardBack.layer {
            CATransaction.begin(); CATransaction.setDisableActions(true)
            layer.shadowPath = CGPath(roundedRect: cardBack.bounds, cornerWidth: Self.cardRadius, cornerHeight: Self.cardRadius, transform: nil)
            CATransaction.commit()
        }
        bar.set(titleSource())
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// Shows the top-left Chats and Compose buttons (`HomeTunables.topLeftButtons`).
    var showsTopLeftButtons = true {
        didSet {
            guard showsTopLeftButtons != oldValue else { return }
            updateButtonVisibility()
        }
    }

    /// Shows the compose button (every list width; off while New Message is on screen or when
    /// top-left buttons are hidden).
    var showsCompose = false {
        didSet {
            guard showsCompose != oldValue else { return }
            updateButtonVisibility()
        }
    }

    private func updateButtonVisibility() {
        // Rail: the list never folds, so there is no Chats button.
        chats.isHidden = !showsTopLeftButtons || frameChoice == .rail
        cardBack.isHidden = frameChoice != .canvas
        compose.isHidden = !showsTopLeftButtons || !showsCompose
        needsLayout = true
    }

    /// The button sits on the traffic lights' line (the list header's top row, `homeLightsRow`),
    /// lights over the column or not, so a toggle of the window's sidebar never moves it up or
    /// down. Under the lights (a folded list, or the chat at the window's left edge with the
    /// window's sidebar closed) it starts after them, as Messages' compose beside its lights;
    /// elsewhere it keeps its inset. In full screen (no lights) it is centred in the header's band.
    /// The traffic lights' row (its line) and what of them lies over the column, at the buttons' last placement (a layout
    /// or a re-check of the lights).
    private var windowControls: (row: CGRect?, over: CGRect?)

    /// The line from the lights' row (else, in full screen, the toolbar band's own line), and what to
    /// keep clear of: the lights and the band at its fully open width (`homeTopRowReserve`), never
    /// its width of the moment, so the corner hover never moves the buttons.
    private var currentWindowControls: (row: CGRect?, over: CGRect?) {
        let reserve = homeTopRowReserve(band: HomeSidebarHeaderLayout.band)
        return (homeLightsRow(band: HomeSidebarHeaderLayout.band) ?? reserve?.line, reserve?.clear)
    }

    /// Re-places Chats and compose when the traffic lights over the column changed (the page moved in its window), at
    /// once. The lights decide only where the buttons sit, so nothing else is laid out here: a live window resize moves
    /// the main pane on every step, and laying out the column's whole subtree (the chat and its transcript) at its size
    /// before the panes took their new one, which the pass then laid out again, cost about 1.6 ms of a 21.7 ms step.
    func updateWindowControlsAvoidance() {
        let controls = currentWindowControls
        guard controls != windowControls else { return }
        placeButtons(controls)
        placeFrame()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        WindowControlsAvoiders.join(self)
        updateWindowControlsAvoidance()
    }

    /// A hidden workspace skipped window updates; re-read its position when shown.
    override func viewDidUnhide() {
        super.viewDidUnhide()
        updateWindowControlsAvoidance()
    }

    override func layout() {
        super.layout()
        placeButtons(currentWindowControls)
        placeFrame()
    }

    /// Chats and compose for `controls` (``currentWindowControls``), kept as the column's last.
    private func placeButtons(_ controls: (row: CGRect?, over: CGRect?)) {
        windowControls = controls
        let frames = Self.buttonFrames(height: bounds.height, row: controls.row, over: controls.over,
                                       scale: window?.backingScaleFactor ?? 2, onLightsLine: frameChoice != .messages)
        chats.frame = frames.chats
        // Rail has no Chats button: compose takes its place.
        compose.frame = chats.isHidden && frameChoice == .rail ? frames.chats : frames.compose
    }

    /// Chats and compose in a column `height` tall (unflipped): one size, ``buttonGap`` apart, centred
    /// on the traffic lights' line (`row`) to the backing pixel, as Messages centres its compose on its
    /// lights. Whole-point rounding put them half a point above the lights when the line fell on a half
    /// point. Chats starts ``composeInset`` in, or ``buttonGap`` after the lights and the accessory when
    /// they lie over the column (`over`). With no lights (full screen) they are centred in the header's band.
    /// `onLightsLine`: a Chief frame's header, whose line is the lights' wherever the lights are.
    static func buttonFrames(height: CGFloat, row: CGRect?, over: CGRect?, scale: CGFloat,
                             onLightsLine: Bool = false) -> (chats: NSRect, compose: NSRect) {
        let s = max(scale, 1)
        let side = HomeChatComposeButton.side
        // On the lights' line only when the lights lie over the column (the buttons sit beside them,
        // as Messages' compose). Elsewhere (the chat right of the list or a pane's strip) they are
        // centred in the header's band, 11 pt from the top: on the lights' line they sat 6 pt from
        // the edge (the person, 2026-11-26: "we still need padding above the imessage
        // compose/sidebar buttons ... ideally center it").
        let midY = (over != nil || onLightsLine ? row?.midY : nil) ?? height - composeCenterY
        var frame = NSRect(x: composeInset, y: ((midY - side / 2) * s).rounded() / s, width: side, height: side)
        if let lights = over, lights.minX < frame.maxX + buttonGap {
            frame.origin.x = max(frame.minX, ((lights.maxX + buttonGap) * s).rounded(.up) / s)
        }
        return (frame, frame.offsetBy(dx: side + buttonGap, dy: 0))
    }
}

/// The Chief frames' page colours (Debug Settings > Home > Chief frame), from the window's colour.
enum HomeFrameColors {
    /// Canvas: the page under the cards, a step darker than the window.
    static func canvas(_ base: NSColor, dark: Bool) -> NSColor {
        base.blended(withFraction: dark ? 0.32 : 0.055, of: .black) ?? base
    }

    /// A card's or a flush column's one-pixel edge.
    static func edge(_ base: NSColor, dark: Bool) -> NSColor {
        base.blended(withFraction: dark ? 0.16 : 0.11, of: dark ? .white : .black) ?? base
    }
}
