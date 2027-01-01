import AppKit
import CmuxNextDesign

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
    /// accessory after them) and Chats: the top row's own gap between its buttons
    /// (`TopRowSpacing.groupGap`), now that both are flat top-row buttons (2026-11-28).
    static var buttonGap: CGFloat { TopRowSpacing.groupGap }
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
        let hideChats = !showsTopLeftButtons
        let hideCompose = !showsTopLeftButtons || !showsCompose
        var changed = false
        if chats.isHidden != hideChats {
            chats.isHidden = hideChats
            changed = true
        }
        if compose.isHidden != hideCompose {
            compose.isHidden = hideCompose
            changed = true
        }
        if changed { needsLayout = true }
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
    }

    struct ButtonLayoutCache: Equatable {
        let height: CGFloat
        let row: CGRect?
        let over: CGRect?
        let scale: CGFloat
        let chatsFrame: NSRect
        let composeFrame: NSRect
    }

    private(set) var cachedButtonLayout: ButtonLayoutCache?

    /// Chats and compose for `controls` (``currentWindowControls``), kept as the column's last.
    private func placeButtons(_ controls: (row: CGRect?, over: CGRect?)) {
        windowControls = controls
        let height = bounds.height
        let scale = window?.backingScaleFactor ?? 2
        if let cached = cachedButtonLayout,
           cached.height == height,
           cached.row == controls.row,
           cached.over == controls.over,
           cached.scale == scale,
           chats.frame == cached.chatsFrame,
           compose.frame == cached.composeFrame {
            return
        }
        let frames = Self.buttonFrames(height: height, row: controls.row, over: controls.over, scale: scale)
        if chats.frame != frames.chats { chats.frame = frames.chats }
        if compose.frame != frames.compose { compose.frame = frames.compose }
        cachedButtonLayout = ButtonLayoutCache(
            height: height,
            row: controls.row,
            over: controls.over,
            scale: scale,
            chatsFrame: frames.chats,
            composeFrame: frames.compose
        )
    }

    /// Chats and compose in a column `height` tall (unflipped): one size, ``buttonGap`` apart, centred
    /// on the traffic lights' line (`row`) to the backing pixel, as Messages centres its compose on its
    /// lights. Whole-point rounding put them half a point above the lights when the line fell on a half
    /// point. Chats starts ``composeInset`` in, or ``buttonGap`` after the lights and the accessory when
    /// they lie over the column (`over`). With no lights (full screen) they are centred in the header's band.
    static func buttonFrames(height: CGFloat, row: CGRect?, over: CGRect?, scale: CGFloat) -> (chats: NSRect, compose: NSRect) {
        let s = max(scale, 1)
        let side = HomeChatComposeButton.side
        // On the lights' line only when the lights lie over the column (the buttons sit beside them,
        // as Messages' compose). Elsewhere (the chat right of the list or a pane's strip) they are
        // centred in the header's band, 11 pt from the top: on the lights' line they sat 6 pt from
        // the edge (the person, 2026-11-26: "we still need padding above the imessage
        // compose/sidebar buttons ... ideally center it").
        let midY = (over != nil ? row?.midY : nil) ?? height - composeCenterY
        var frame = NSRect(x: composeInset, y: ((midY - side / 2) * s).rounded() / s, width: side, height: side)
        if let lights = over, lights.minX < frame.maxX + buttonGap {
            frame.origin.x = max(frame.minX, ((lights.maxX + buttonGap) * s).rounded(.up) / s)
        }
        return (frame, frame.offsetBy(dx: side + buttonGap, dy: 0))
    }
}
