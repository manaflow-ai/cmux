import AppKit
import CmuxNextDesign
import CmuxNextIcons
import QuartzCore
/// One tab, drawn entirely with CALayers inside the strip's single view (no
/// NSView per tab). The strip owns all mouse handling and sets `frame` once
/// per change (its target); `layoutLayers()` repositions the sublayers
/// synchronously, and the strip's move animates both on one curve.
final class TabCell {
    /// Root layer, a sublayer of the strip's tab clip layer.
    let layer = CALayer()
    /// VoiceOver and automation element for this tab.
    let accessibility = TabAccessibilityElement()
    /// The strip's handler behind the element's Mute tab / Unmute tab action.
    var accessibilityToggleAudio: (@MainActor () -> Void)? { didSet { updateAccessibility() } }
    /// The strip's handler behind the element's Exit Zoom action, while the tab shows the zoom indicator.
    var accessibilityToggleZoom: (@MainActor () -> Void)? { didSet { updateAccessibility() } }
    private(set) var item: TabItem
    /// Instant (L4): the content switches in one frame, so the highlight does too.
    var isSelected = false {
        didSet {
            guard oldValue != isSelected else { return }
            updateStacking()
            stateChanged(animated: false)
        }
    }
    /// One of several selected tabs (Cmd- or Shift-click) that is not the active one: a lighter
    /// fill than the active tab's (`Palette.secondarySelectionFill`, Chrome's selected tabs).
    var isMultiSelected = false { didSet { if oldValue != isMultiSelected { stateChanged(animated: false) } } }
    var isHovered = false { didSet { if oldValue != isHovered { stateChanged() } } }
    var isCloseHovered = false { didSet { if oldValue != isCloseHovered { updateColors(animated: true, showing: isCloseHovered) } } }
    var isClosePressed = false { didSet { if oldValue != isClosePressed { updateColors(animated: false) } } }
    /// The pointer is on the speaker button, or presses it (TabCell+AudioBadge).
    var isAudioHovered = false { didSet { if oldValue != isAudioHovered { updateColors(animated: true, showing: isAudioHovered) } } }
    var isAudioPressed = false { didSet { if oldValue != isAudioPressed { updateColors(animated: false) } } }
    /// The selected tab of a zoomed pane: VoiceOver says so and offers Exit Zoom. The tab draws
    /// nothing for it; the pane's indicator is at its top-right (`PaneZoomIndicatorView`).
    var showsZoom = false {
        didSet { if oldValue != showsZoom { updateAccessibility() } }
    }
    var isLifted = false {
        didSet {
            guard oldValue != isLifted else { return }
            updateLift()
            // The flush corner's foot comes off while the tab is lifted, and back on the drop.
            if cornerFoot > 0, isSelected { layoutLayers() }
        }
    }
    /// The strip's window is main (in front); off, the selected tab's fill is dimmer (never
    /// gone: a pane's active tab always looks active), so only it repaints.
    var isWindowMain = true { didSet { if oldValue != isWindowMain, isSelected { updateColors(animated: false) } } }
    /// The strip's window is on screen and not fully covered: a busy indicator spins only then
    /// (cx-qtgj2: a minimized or covered window costs no spinner frames).
    var isWindowVisible = true {
        didSet {
            guard oldValue != isWindowVisible else { return }
            if item.isBusy { updateSpinner() }
            updateNeedsYouGlowMotion()
        }
    }
    /// The strip shows in its window (not a parked workspace's strip or a hidden screen bar). An
    /// app-wide indicator resync (the app coming back to the front) reaches the cell only then, so
    /// an activation costs the tabs on screen, not every busy tab of the session; a resync that
    /// came while hidden runs when the strip shows again.
    var isStripShown = true {
        didSet {
            if isStripShown, !oldValue, owesIndicatorResync {
                statusIndicatorResync()
            } else if isStripShown != oldValue, item.isBusy {
                updateSpinner()
            }
            if isStripShown != oldValue { updateNeedsYouGlowMotion() }
        }
    }
    /// A resync arrived while the strip was hidden (TabCell+StatusIndicator).
    var owesIndicatorResync = false
    /// The selected (or lifted) tab's fill shows: always for the pane's active tab, in a
    /// background window too (Lawrence 2026-10-20, a tab with no pill read as inactive).
    var fillsSelection: Bool { isSelected || isLifted }
    /// The flush corner (`chrome.cornerFlush`): how far below the pill the strip's bottom is, where the selected tab runs; 0 when off.
    var cornerFoot: CGFloat = 0 {
        didSet { if cornerFoot != oldValue, isSelected { stateChanged(animated: false) } }
    }
    /// The flush corner's fillets (`TabCell+CornerFeet`), made on first use; skips leading: on the card's edge, no fillet.
    var cornerFeetLayer: CAShapeLayer?
    /// The gooey tabs' blob (`TabStripGoo`) draws this selected tab's folder: its own fill and fillets go clear.
    weak var gooFill: CAShapeLayer? { didSet { if gooFill !== oldValue { stateChanged(animated: false) } } }
    var cornerFeetSkipsLeading = false {
        didSet { if cornerFeetSkipsLeading != oldValue, isSelected { layoutLayers() } }
    }
    /// The selected tab runs into the card (``cornerFoot``); a lifted (dragged) tab is a pill again.
    var runsIntoCard: Bool { cornerFoot > 0 && isSelected && !isLifted }
    /// The active website's chrome color (0xAARRGGBB), applied while this tab connects into the card.
    var siteChromeARGB: UInt32? {
        didSet { if oldValue != siteChromeARGB, isSelected { updateColors(animated: false) } }
    }
    /// Resolved fill and contrasting ink matching the active website when this tab connects into the card.
    /// Nil for Shell, inactive tabs, lifted/dragged tabs, and non-website tabs.
    var activeSiteChrome: (fill: CGColor, ink: NSColor, isDark: Bool)? {
        guard runsIntoCard, let argb = siteChromeARGB else { return nil }
        let bg = ThemeRGB(hex: argb & 0x00FF_FFFF)
        let isDark = bg.relativeLuminance < 0.179
        let ink = (isDark ? ThemeRGB(hex: 0xF2F3F5) : ThemeRGB(hex: 0x1D1F23)).nsColor
        return (bg.nsColor.cgColor, ink, isDark)
    }
    /// The share of the selected fill's alpha a background window's active tab keeps.
    static let backgroundWindowSelectionShare = PaneTabRowFieldRow.backgroundWindowFillShare
    /// Hover may start the title marquee (off while a drag or rename runs).
    var allowsMarquee = true { didSet { if !allowsMarquee { titleFade.stopMarquee(animated: false) } } }
    /// A closing tab keeps the content it showed when the close began
    /// (`TabCell+Motion`).
    var isClosing = false { didSet { if oldValue != isClosing { closingChanged() } } }
    var closingVisibility: TabChromeVisibility?
    /// The parts following a moving width (`TabCell+InnerPath`); nil at rest.
    var innerPath: InnerPath?
    /// The title's geometry of the last `layoutParts(onPath: true)` sample; nil when it hides there.
    var pathTitle: TitleFade.Sample?
    /// Created on the first occlusion (`occlude(visible:)`).
    private(set) var occlusionMaskIfMade: CALayer?
    var occlusionMask: CALayer {
        if let occlusionMaskIfMade { return occlusionMaskIfMade }
        let mask = CALayer()
        occlusionMaskIfMade = mask
        return mask
    }
    var style: TabStripStyle = .chrome { didSet { if oldValue != style { layoutLayers() } } }
    var metrics: TabStripMetrics = .standard {
        didSet {
            guard oldValue != metrics else { return }
            layoutLayers()
            updateColors(animated: false)
        }
    }
    /// The strip's theme scope; colors resolve against it. The strip sets it
    /// again on every theme change, so each assignment re-applies colors.
    var themeScope: ThemeScope = .app {
        didSet { updateColors(animated: false) }
    }
    /// Backing scale of the strip's window. Starts at 1 to match a new
    /// layer's `contentsScale`, so the first real assignment (2 on Retina)
    /// always reaches the layers instead of being skipped as unchanged.
    var scale: CGFloat = 1 {
        didSet {
            guard oldValue != scale else { return }
            for sublayer in [titleLayer, iconLayer, closeGlyphLayer, machineLayer, hibernationRingLayer].compactMap(\.self) as [CALayer] { sublayer.contentsScale = scale }
            spinnerLayer?.contentsScale = scale
            updateColors(animated: false)
            layoutLayers()
        }
    }
    var frame: CGRect {
        get { layer.frame }
        set { setFrame(newValue, laysOut: true) }
    }

    /// How many times the strip wrote this cell's frame (``setFrame(_:laysOut:)``) and laid out its parts
    /// (``layoutLayers()``): what a strip change cost per cell, for the resize work tests (SMOOTH-STRIP).
    private(set) var workCounts = (frames: 0, layouts: 0)

    /// `laysOut` false: the caller adds the strip move of the new size first, then calls
    /// `layoutLayers()`, so the parts follow the path once (`TabStripView.applyFrames`).
    func setFrame(_ frame: CGRect, laysOut: Bool) {
        workCounts.frames &+= 1
        let resized = layer.frame.size != frame.size
        layer.frame = frame
        if resized, laysOut { layoutLayers() }
    }

    var bounds: CGRect { CGRect(origin: .zero, size: layer.bounds.size) }
    /// The tab's rounded pill (its background) in this cell's coordinates.
    var pillFrameInCell: CGRect { backgroundLayer.frame }

    let backgroundLayer = CALayer()
    let iconLayer = CALayer()
    let titleLayer = ChromeTextLayer()
    let separatorLayer = TabCell.makeSeparatorLayer()
    /// A colored tab's glass tint (`TabCell+Glass`): made on first need, removed when the tab has no color.
    var glassLayer: CAGradientLayer?
    /// Fades the clipped title and runs its hover marquee (one mask layer,
    /// present only while the title is clipped).
    private(set) lazy var titleFade = TitleFade(textLayer: titleLayer, gate: Motion.tabs)
    // Created on first need and removed when unused, so 100 idle tabs cost
    // five layers each (architecture.md 3): spinner while busy, badge while
    // unread or showing status, close button on the selected/hovered tab.
    var spinnerLayer: StatusIndicatorLayer?
    var isSpinnerExiting = false; var spinnerFadeGeneration = 0
    /// The unread dot about to take the leaving spinner's place fades in with its exit (`TabBusyUnreadMark`).
    var dotFadesIn = false
    /// The leaving spinner fades out in the status slot it held, under the dot taking its place, never in the
    /// cluster beside it, so the title's end holds through the hand-over (`TabBusyUnreadMark`).
    var spinnerExitsInSlot = false
    var badgeLayer: CALayer?
    var statusGlyphLayer: StatusIndicatorLayer? // a status icon set's badge mark (TabCell+StatusBadge)
    var closeBackgroundLayer: CALayer?
    var closeGlyphLayer: CALayer?
    /// Last tint applied to `closeGlyphLayer` (rest: `Palette.textSecondary`, hovered/pressed: `Palette.textPrimary`).
    var closeGlyphTint: NSColor?
    /// The machine badge, created while the item names a remote machine.
    var machineLayer: ChromeTextLayer?
    /// The machine badge as a glyph (`TabItem.machineBadgeIcon`), in place of `machineLayer`.
    var machineIconLayer: CALayer?
    var themeBadgeLayer: CALayer?
    var profileLayer: CALayer? // browser profile dot (TabCell+ProfileBadge)
    var presenceLayer: CALayer? // the acting agent's dot (TabCell+PresenceDot)
    var audioLayer: CALayer? // speaker of a tab playing sound (TabCell+AudioBadge)
    var audioBackgroundLayer: CALayer? // the speaker button's hover and press fill
    var hibernationRingLayer: CAShapeLayer? // dotted ring of a hibernated tab (TabCell+HibernationRing)
    var needsYouGlowLayer: CALayer? // the waiting tab's halo in place of its mark (TabCell+NeedsYouGlow)
    var countPillLayer: CALayer? // an agent chat's count pill, `experiments.agentBadges` (TabCell+CountPill)

    var hasCloseLayers: Bool { closeBackgroundLayer != nil || closeGlyphLayer != nil }

    private(set) var visibility = TabChromeVisibility(showsIcon: true, showsTitle: true, showsClose: false, centersContent: false)
    /// Close button frame in this view's coordinates, or nil when hidden. Set with `setCloseButtonRect(_:pill:)`.
    var closeButtonRect: CGRect?

    /// Title font; the strip updates it when the tab or chrome font size changes.
    var titleFont = Typography.tabTitle {
        didSet {
            guard titleFont != oldValue else { return }
            titleLayer.font = titleFont
            measuredTitle = nil
            layoutLayers()
        }
    }
    private var measuredTitle: (String, CGFloat)?
    /// Set while a hover change lays out, so the x and the title fade.
    private(set) var animatesCloseChange = false

    init(item: TabItem) {
        self.item = item
        layer.actions = Self.noActions
        // Anchored at the leading edge: a strip move of the width never moves the tab's x, so a
        // dragged tab whose width still moves keeps its edge under the pointer.
        layer.anchorPoint = .zero
        buildLayers()
        applyItem(previous: nil)
    }

    func update(item newItem: TabItem) {
        isClosing = false // a tab the model still lists is not closing
        guard newItem != item else { return }
        let previous = item
        item = newItem
        applyItem(previous: previous)
    }

    // MARK: - Layers

    private func buildLayers() {
        let root = layer
        root.masksToBounds = false
        backgroundLayer.cornerCurve = .circular // Helium's tab: a circular-arc SkRRect, not a squircle
        iconLayer.contentsGravity = .resizeAspect
        titleLayer.font = titleFont
        // Titles are clipped by TitleFade, never Core Text truncation. Starting with a
        // truncation mode leaves a new cell drawing a stale partial glyph before its first
        // layout decides the visible width.
        titleLayer.truncation = nil
        for sublayer in [backgroundLayer, separatorLayer, iconLayer, titleLayer] {
            sublayer.actions = Self.noActions
            root.addSublayer(sublayer)
        }
        // Fills fade; geometry never implicitly animates.
        backgroundLayer.actions = ["backgroundColor": Self.fade, "shadowOpacity": Self.fade, "bounds": NSNull(), "position": NSNull(),
                                   "borderWidth": NSNull(), "borderColor": NSNull(), "shadowRadius": NSNull(), "shadowOffset": NSNull()]
    }

    static let noActions: [String: any CAAction] = [
        "bounds": NSNull(), "position": NSNull(), "zPosition": NSNull(), "contents": NSNull(), "opacity": NSNull(),
        "hidden": NSNull(), "string": NSNull(), "foregroundColor": NSNull(), "backgroundColor": NSNull(),
        "mask": NSNull(), "path": NSNull(), "strokeColor": NSNull(), "sublayers": NSNull(),
    ]

    /// Takes its duration from the `Motion.transaction` it runs in.
    static let fade = Motion.fadeAction

    private func applyItem(previous: TabItem?) {
        if previous?.title != item.title {
            measuredTitle = nil
            let old = titleLayer.string
            titleLayer.string = displayTitle
            renameTitle(from: previous?.title, drawn: old)
        }
        if previous?.indicator != item.indicator || previous?.busyStyle != item.busyStyle {
            updateSpinner()
        }
        if previous?.status != item.status || previous?.blockedKind != item.blockedKind { updateStatusGlyph() }
        if previous?.machineBadge != item.machineBadge || previous?.machineBadgeIcon != item.machineBadgeIcon || previous?.machineName != item.machineName { updateMachineBadge() } // its color follows the machine's pick
        if previous?.themeBadge != item.themeBadge { updateThemeBadge() }
        if previous?.profileBadge != item.profileBadge { updateProfileBadge() }
        if previous?.presence != item.presence { updatePresenceDot() }
        if previous?.audio != item.audio { updateAudioBadge() }
        if previous?.agentBadgeCount != item.agentBadgeCount { updateCountPill(from: previous?.agentBadgeCount, animated: previous != nil) }
        // Animated only for a tab that hibernates or wakes while it is in the strip.
        if (previous?.isDormant ?? false) != item.isDormant { updateHibernationRing(animated: previous != nil) }
        updateColors(animated: false)
        updateAccessibility()
        layoutLayers()
    }

    /// The name this Mac's inline rename just committed: its echo is direct manipulation (DESIGN.md
    /// 1.4 rule 4), already drawn by the editor, so it swaps without the crossfade. The next title
    /// change clears it.
    var directTitle: String?

    /// A rename (on another device, by an agent) rolls the title in place as
    /// the agent chat's live line rolls a new tool call (`MotionGate.rollTitle`;
    /// Leo, 2026-11-08: "when workspaces get renamed (esp by agents) it should
    /// have that same fade in animation that the tool call situation has"), and
    /// crossfades on `crossfade` where movement does not animate
    /// (plans/cmux-next/sync-ux/DESIGN.md 1.4 rule 6): the tab's width comes
    /// from the strip's layout, not from the text, so nothing else moves. A
    /// cell's first title and an untitled tab swap at once; there is no fade
    /// when fades are off. Runs after the new string is set, before layout.
    private func renameTitle(from old: String?, drawn: String) {
        let direct = directTitle
        directTitle = nil
        guard let old, !old.isEmpty, !item.title.isEmpty, item.title != direct else { return }
        // The strip's tab layers live in a FlippedView.
        if Motion.tabs.rollTitle(titleLayer, from: drawn, flipped: true, in: nil) { return }
        let seconds = Motion.tabs.duration(.crossfade)
        guard seconds > 0 else { return }
        let transition = Motion.crossfadeAction
        transition.duration = seconds
        transition.timingFunction = Motion.fadeCurve
        titleLayer.add(transition, forKey: "cmux.tabRename")
    }

    var displayTitle: String {
        item.title.isEmpty ? Strings.untitled : item.title
    }

    private func stateChanged(animated: Bool = true) {
        updateColors(animated: animated)
        updateAccessibility()
        // Hover shows or hides the x: its fade and the title's fade under
        // it animate (Motion `hover`); nothing moves.
        animatesCloseChange = animated
        layoutLayers()
        animatesCloseChange = false
        updateMarquee()
    }

    /// The pointer resting on a clipped title scrolls it after the hover
    /// delay; leaving stops it at once (TitleFade, Motion `MotionMarquee`).
    private func updateMarquee() {
        // Not while the parts follow a moving width (the title's frames are the path's); the rest
        // layout at the path's end starts it.
        if isHovered, allowsMarquee, !isLifted, visibility.showsTitle, innerPath == nil {
            titleFade.startMarquee()
        } else {
            titleFade.stopMarquee()
        }
    }

    private func updateLift() {
        themeScope.perform { backgroundLayer.shadowColor = Palette.shadow.cgColor }
        // The raised elevation step (PopupStyle.elevation2), not a darker drag shadow.
        let elevation = PopupStyle.elevation2
        backgroundLayer.shadowRadius = elevation.layerRadius
        backgroundLayer.shadowOffset = elevation.layerOffset(flipped: true)
        Motion.tabs.set(backgroundLayer, "shadowOpacity", to: Float(isLifted ? elevation.alpha : 0), fade: .lift)
        updateStacking()
        if isLifted { titleFade.stopMarquee(animated: false) }
        // The lifted fill reads as solid from the first frame, so nothing it
        // passes over (a group chip) shows through while it would ease in.
        updateColors(animated: !isLifted)
    }

    /// `showing` is whether the fill that changed shows: the tab's by
    /// default, the close button's for its own hover.
    func updateColors(animated: Bool, showing: Bool? = nil) {
        let token = animated ? ChromeHover.fade(showing: showing ?? (isLifted || fillsSelection || isMultiSelected || isHovered)) : nil
        // An instant change also ends a fill still easing in.
        if (token.map(Motion.tabs.duration) ?? 0) == 0 {
            for layer in [backgroundLayer, audioBackgroundLayer].compactMap({ $0 }) { layer.removeAnimation(forKey: "backgroundColor") }
        }
        Motion.tabs.transaction(token) { applyColors(animated: animated) }
    }

    private func applyColors(animated: Bool) {
        themeScope.perform {
            backgroundLayer.shadowColor = Palette.shadow.cgColor
            let multi = isMultiSelected && !isSelected
            let selection = (isWindowMain || isLifted ? Palette.selectionFill
                : Palette.selectionFill.withAlphaComponent(Palette.selectionFill.alphaComponent * Self.backgroundWindowSelectionShare)).onByteAlpha
            // On Subtle Tone's ink frame every state is one theme step over the frame (`Metrics.frameStateFills`,
            // `FrameTone`), the same ink and the same transparency as the frame, the goo and the folder.
            let onFrame = Metrics.frameStateFills(themeScope.tokens)
            let hover = onFrame?.hover ?? Palette.hoverFill
            let fill: NSColor? = fillsSelection ? selection : multi ? (onFrame?.hover ?? Palette.secondarySelectionFill)
                : (isHovered && DesignSettings.shared.showsHoverFills ? hover : nil)
            backgroundLayer.backgroundColor = fill?.cgColor
            let shellActivePill = CornerFlush.isShellActive && TabLayoutStyle.current == .shell
                && fillsSelection && !runsIntoCard
            let floatingHoverPill = CornerFlush.isShellActive && !fillsSelection && !multi && !isLifted
                && isHovered && DesignSettings.shared.showsHoverFills
            if shellActivePill {
                let tokens = themeScope.tokens
                let dark = tokens.isDark
                let frosted = !WindowBackdrop.current(tokens, reduceTransparency: ReduceTransparency.shared.isEnabled).panesPaintBackground
                    && !ReduceTransparency.shared.isEnabled
                let highlighted = isWindowMain || isLifted
                let fg = tokens.textPrimary.withAlpha(1).nsColor
                let pillFill = Palette.shellActiveTabFill(highlighted: highlighted)
                let pillBorder: NSColor = dark
                    ? fg.withAlphaComponent(highlighted ? (frosted ? 0.12 : 0.09) : 0.05)
                    : fg.withAlphaComponent(highlighted ? 0.08 : 0.05)
                backgroundLayer.backgroundColor = pillFill.cgColor
                backgroundLayer.borderWidth = Metrics.lineWidth(0.5)
                backgroundLayer.borderColor = pillBorder.cgColor
                if !isLifted {
                    backgroundLayer.shadowRadius = dark ? 2 : 1.5
                    backgroundLayer.shadowOffset = CGSize(width: 0, height: 1)
                    backgroundLayer.shadowOpacity = Float(dark ? (isWindowMain ? 0.24 : 0.10) : (isWindowMain ? 0.07 : 0.035))
                }
            } else if floatingHoverPill {
                let tokens = themeScope.tokens
                let dark = tokens.isDark
                let fg = tokens.textPrimary.withAlpha(1).nsColor
                let hoverFill = fg.withAlphaComponent(dark ? 0.055 : 0.045)
                let hoverBorder = fg.withAlphaComponent(dark ? 0.05 : 0.04)
                backgroundLayer.backgroundColor = hoverFill.cgColor
                backgroundLayer.borderWidth = Metrics.lineWidth(0.5)
                backgroundLayer.borderColor = hoverBorder.cgColor
                backgroundLayer.shadowOpacity = 0
            } else {
                backgroundLayer.borderWidth = 0
                backgroundLayer.borderColor = nil
                if !isLifted { backgroundLayer.shadowOpacity = 0 }
            }
            // The flush corner: the content's own glass (`Palette.folderTabFill`: what the content paints, with the
            // chrome's shade cut away under the tab), or the active website's chrome color in Connected Tab Sheet,
            // so the tab, its concave fillets, and the omnibar read as one continuous surface.
            let site = activeSiteChrome
            let folderCGColor = site?.fill ?? (Palette.folderTabFill ?? selection).cgColor
            if runsIntoCard { backgroundLayer.backgroundColor = gooFill == nil ? folderCGColor : nil }
            for feet in [cornerFeetLayer, gooFill] { feet?.fillColor = folderCGColor }
            if isLifted && !shellActivePill {
                // The floating-card token (`Palette.elevatedBackground`, the window a step toward the text) keeps the
                // tabs sliding under it quiet: solid when opaque, thicker glass when translucent.
                // glass-opaque-allow: `dragLiftFill` keeps it translucent over glass; solid only in an opaque window.
                // On Subtle Tone's frame, the card's own surface (`Metrics.frameLiftSurface`): the folder picked up.
                let lift = Metrics.frameLiftSurface(themeScope.tokens) ?? Palette.elevatedBackground
                backgroundLayer.backgroundColor = WindowBackdrop.dragPreview(themeScope).dragLiftFill(lift).cgColor
            }
            // A hibernated tab keeps its title color (Chrome's discarded tabs do too); the ring marks it.
            let text = site?.ink ?? (isSelected ? Palette.textPrimary : Palette.textSecondary)
            hibernationRingLayer?.strokeColor = Self.hibernationRingColor.cgColor
            applyNeedsYouGlowColor()
            titleLayer.foregroundColor = text.cgColor
            machineLayer?.foregroundColor = item.machineBadgeColor.cgColor
            applyMachineIcon()
            applyProfileDotColors()
            applyPresenceDotColor()
            applyAudioIcon()
            applyCountPillColors()
            let indicatorColors = StatusIndicatorLayer.Colors.current(loading: StatusIndicatorAppearance.shared.config.settings.color)
            var spinnerColors = indicatorColors
            if combinedBusyUnread == .tintedSpinner {
                spinnerColors.spinner = Palette.notificationBlue.cgColor
                spinnerColors.working = Palette.notificationBlue.cgColor
            }
            spinnerLayer?.colors = spinnerColors
            statusGlyphLayer?.colors = indicatorColors
            // A colored tab says its color with its glass tint, so its icon keeps the tab's own ink: the person's color
            // wins over an agent's identity hue (#34670), which would otherwise draw a second color on the glass.
            let tone = item.tint == nil ? AgentIdentityTone.rgb(item.agentTone, tokens: themeScope.tokens)?.nsColor : nil
            iconLayer.contents = iconImage(tint: tone ?? text)
            applyGlass()
            applySeparatorColor()
        }
        applyCloseColors(animated: animated)
        applyBadgeColor()
    }

    /// The tab shows a status the hovered x stands in for (`TabChromeVisibility.closeReplacesStatus`): its
    /// spinner, a status mark or the unread dot.
    var hasStatusMark: Bool {
        guard metrics.hoverCloseSwap != .beside else { return false }
        return (spinnerLayer != nil && !isSpinnerExiting) || hasStateMark
    }

    /// The tab draws its unread or status mark (`badgeColor`, or a status icon set's glyph).
    var hasStateMark: Bool { item.status != .none || showsUnreadDot }

    /// How a busy tab with unread output draws (`TabStripMetrics.busyUnreadMark`, else the Debug tunable).
    var busyUnreadLook: TabBusyUnreadMark { metrics.busyUnreadMark ?? TabTunables.busyUnreadMark.value }

    /// The look the unread dot and the busy indicator share as one mark in the status slot, nil while they draw
    /// apart (the `pair` look, no spinner showing, or a status, which keeps its own mark).
    var combinedBusyUnread: TabBusyUnreadMark? {
        guard item.status == .none, showsUnreadDot, let spinnerLayer, !isSpinnerExiting, spinnerLayer.plan.glyph != .none else { return nil }
        let look = busyUnreadLook
        return look == .pair ? nil : look
    }

    /// theme-scoped: resolved by callers inside `themeScope.perform`.
    var badgeColor: NSColor? {
        switch item.status {
        case .needsInput: return Palette.statusAttention // the sidebar's needs-input dot too
        case .success: return Palette.success
        case .failure: return Palette.danger
        case .none: return showsUnreadDot ? Palette.notificationBlue : nil
        }
    }

    // MARK: - Layout

    /// Rounds to the device pixel grid so icons, glyphs, and hairlines stay crisp.
    func pixel(_ value: CGFloat) -> CGFloat {
        (value * scale).rounded() / scale
    }

    /// Lays the parts out for the cell's width. While a strip move changes that width, the parts follow
    /// the moving bounds frame by frame on the render server (`retimeInner`); at rest they are placed.
    func layoutLayers() {
        workCounts.layouts &+= 1
        let now = CACurrentMediaTime()
        let path = MotionPath(layer, "bounds.size", now: now)
        if path.isExact, let end = path.end, end > now + 0.001 {
            retimeInner(path, now: now, end: end)
        } else {
            let wasOnPath = innerPath != nil
            endInnerPath()
            layoutParts(slotWidth: bounds.width, onPath: false)
            if wasOnPath { updateMarquee() }
        }
        Motion.tabs.settleTitleRoll(titleLayer) // one title: a rename's outgoing copy stays only where the title still is
    }

    /// The icon's leading x in a pill `pillWidth` wide for `form`: the content inset beside a title,
    /// centered alone, or centered in the room left of the x.
    private static func iconX(form: TabChromeVisibility, pillWidth: CGFloat, metrics m: TabStripMetrics) -> CGFloat {
        guard form.centersContent, form.showsIcon else { return m.contentLeadingInset }
        return form.showsClose
            ? max(m.contentLeadingInset / 2, (pillWidth - m.closeButtonSize - m.contentTrailingInset - m.iconSize) / 2)
            : (pillWidth - m.iconSize) / 2
    }

    /// Lays the parts out for a slot `slotWidth` wide. `onPath`: one sample of a moving width
    /// (`retimeInner`): no part is removed (it hides), nothing fades, and the title's geometry is
    /// recorded in `pathTitle` instead of applied. `form`: the path's form at this sample
    /// (`TabChromeVisibility.path`); nil lays out the rest form of the width.
    /// `yielding`: the second pass for a title the marks squeezed below its minimum, where `metrics.crowdedMarks`
    /// gives the title their room.
    func layoutParts(slotWidth: CGFloat, onPath: Bool, form: TabChromeVisibility? = nil, yielding: Bool = false) {
        let slot = CGRect(x: 0, y: 0, width: slotWidth, height: layer.bounds.height)
        let m = metrics
        // The pill leaves the gap to the next tab at its trailing side (the
        // first pill starts on the border's line); content lays out in it.
        let bounds = m.pillFrame(slotWidth: slot.width, height: slot.height)
        visibility = closingVisibility ?? form ?? TabChromeVisibility.resolve(
            width: slot.width,
            isPinned: item.isPinned,
            isSelected: isSelected,
            isHovered: isHovered,
            isClosable: item.isClosable,
            hasStatus: hasStatusMark,
            style: style,
            metrics: m
        )
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        // In Connected Tab Sheet, unselected and hovered tabs float as detached pills (matching Shell)
        // with clean breathing room above the card rim and beside the selected tab's concave fillets.
        let floatsInConnectedSheet = CornerFlush.isShellActive && TabLayoutStyle.current == .connectedSheet
            && !runsIntoCard && !isLifted && bounds.width > 12 && bounds.height > 12
        let pillFrame = floatsInConnectedSheet ? bounds.insetBy(dx: 1.5, dy: 1) : bounds
        backgroundLayer.frame = pillFrame
        layoutNeedsYouGlow(pill: pillFrame, onPath: onPath)
        layoutSeparator(slot: slot, pill: bounds)
        // At most half the pill's height: a capsule (`appearance.tabShape` rounded) on a pill shorter than the tab.
        backgroundLayer.cornerRadius = min(m.cornerRadius, pillFrame.height / 2)
        // A folder tab takes the circular curve of its shade cut-out and fillets (``folderPath()``, ``feetPath``), so a
        // squircle `tabs.cornerCurve` leaves no halo of shade at its top corners.
        backgroundLayer.cornerCurve = runsIntoCard ? .circular : Metrics.tabCornerCurve
        // The flush corner: the selected tab runs down into the card, rounded only on top (no foot, no point).
        backgroundLayer.maskedCorners = runsIntoCard ? [.layerMinXMinYCorner, .layerMaxXMinYCorner]
            : [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner]
        if runsIntoCard { backgroundLayer.frame.size.height += cornerFoot }
        layoutCornerFeet()

        let midY = bounds.height / 2
        let iconSide = m.iconSize
        var closeRect: CGRect?
        if let x = visibility.closeButtonOriginX(pillWidth: bounds.width, metrics: m) {
            let side = m.closeButtonSize
            closeRect = CGRect(x: pixel(x), y: pixel(midY - side / 2), width: side, height: side)
        }
        var iconX = Self.iconX(form: visibility, pillWidth: bounds.width, metrics: m)
        // Lawrence 2026-10-20: "i should not see layout shift here at all". Hover shows or hides the
        // x and the title; the favicon stays where the unhovered form put it while it fits before the x.
        if isHovered, visibility.showsIcon, let closeRect {
            let rest = TabChromeVisibility.resolve(
                width: slot.width, isPinned: item.isPinned, isSelected: isSelected, isHovered: false,
                isClosable: item.isClosable, style: style, metrics: m)
            let restX = Self.iconX(form: rest, pillWidth: bounds.width, metrics: m)
            if rest.showsIcon, pixel(restX) + iconSide <= closeRect.minX + 0.5 { iconX = restX }
        } else if visibility.closeReplacesStatus, !visibility.showsIcon {
            // The x took an untitled tab's icon slot: the icon and its marks fade out where they were at rest.
            let rest = TabChromeVisibility.resolve(
                width: slot.width, isPinned: item.isPinned, isSelected: isSelected, isHovered: false,
                isClosable: item.isClosable, hasStatus: hasStatusMark, style: style, metrics: m)
            iconX = Self.iconX(form: rest, pillWidth: bounds.width, metrics: m)
        }
        let iconFrame = CGRect(x: pixel(iconX), y: pixel(midY - iconSide / 2), width: iconSide, height: iconSide)
        // Lawrence 2026-10-19: nothing but the favicon (or the tab's icon) draws in the leading
        // slot; the unread or status mark, the loading indicator and the other marks draw in the
        // trailing cluster (TabCell+TrailingMarks). A tab too narrow for its title has no
        // trailing room, so there they keep the icon's corner as before.
        let marksOnIcon = !visibility.showsTitle || (yielding && m.crowdedMarks == .onIcon)
        // Agent identity can be a custom image or symbol as well as a brand mark. Working keeps
        // that artwork under a small spinner badge; browser loading still replaces its favicon.
        let spinnerOnIcon = marksOnIcon && spinnerLayer != nil
        let spinnerBadgesMark = spinnerOnIcon && (item.indicator.isWorking || { switch item.icon { case .agentMark, .terminalAgentMark: true; default: false } }())
        let showsIconArt = visibility.showsIcon && (!spinnerOnIcon || spinnerBadgesMark)
        // Bounds and position, not frame: a hibernated tab's icon is scaled (TabCell+HibernationRing).
        iconLayer.bounds = CGRect(origin: .zero, size: iconFrame.size)
        iconLayer.position = CGPoint(x: iconFrame.midX, y: iconFrame.midY)
        layoutHibernationRing(iconFrame: iconFrame, visible: showsIconArt)
        // `bounds` is the pill before a folder tab's foot: the tint stays on the tab, never down in the card.
        layoutGlass(pill: bounds)
        // A hover that gives an untitled tab's slot to the x fades the icon and its marks with the x (and back).
        let fadesStatus = animatesCloseChange && !onPath && m.hoverCloseSwap != .instant
        setStatusMark(iconLayer, shown: showsIconArt, was: iconLayer.opacity, animated: fadesStatus, landsShown: true)
        if marksOnIcon {
            // Opacities before this layout, so the hover fades from what showed.
            let iconMarks = iconMarkLayers
            let before = iconMarks.map(\.opacity)
            // Yielding to the x, the marks keep their place and fade out below.
            let marksPlaced = visibility.showsIcon || visibility.closeReplacesStatus
            layoutThemeBadge(frame: themeBadgeIconFrame(iconFrame: iconFrame), visible: marksPlaced)
            if let spinnerLayer {
                if !isSpinnerExiting { spinnerLayer.layer.opacity = marksPlaced ? 1 : 0 }
                if spinnerBadgesMark {
                    let side = pixel(iconFrame.width * 0.55)
                    spinnerLayer.frame = CGRect(x: pixel(iconFrame.maxX - side + Metrics.space1), y: pixel(iconFrame.maxY - side + Metrics.space1),
                                                width: side, height: side)
                } else {
                    spinnerLayer.frame = iconFrame.insetBy(dx: Metrics.space1, dy: Metrics.space1)
                }
            }
            layoutStateMark(iconFrame: iconFrame, visible: marksPlaced, onPath: onPath)
            if visibility.closeReplacesStatus || fadesStatus {
                for (layer, was) in zip(iconMarks, before) {
                    setStatusMark(layer, shown: visibility.showsIcon, was: was, animated: fadesStatus)
                }
            }
        }

        if let closeRect {
            let appearing = !hasCloseLayers
            let (closeBackgroundLayer, closeGlyphLayer) = makeCloseLayers()
            // Match the sidebar workspace row's close button (`SidebarIconButton.rowClose`): a `closePlateSide` square
            // with its continuous proportional corner, centered on `closeRect`, kept inside the pill and clear of the icon.
            var plateSide = min(m.closePlateSide, bounds.height, 2 * (bounds.width - closeRect.midX))
            if visibility.showsIcon, iconFrame.maxX <= closeRect.minX { plateSide = min(plateSide, 2 * (closeRect.midX - iconFrame.maxX - 1)) }
            plateSide = max(closeRect.width, plateSide)
            let plate = CGRect(x: pixel(closeRect.midX - plateSide / 2), y: pixel(midY - plateSide / 2), width: plateSide, height: plateSide)
            closeBackgroundLayer.frame = plate
            closeBackgroundLayer.cornerRadius = min(m.closeCornerRadius, plateSide / 2)
            let glyphSide = min(m.closeGlyphSize, plateSide)
            let glyph = CGRect(x: pixel(plate.midX - glyphSide / 2), y: pixel(plate.midY - glyphSide / 2), width: glyphSide, height: glyphSide)
            closeGlyphLayer.frame = glyph
            if let mask = closeGlyphLayer.mask { mask.frame = CGRect(origin: .zero, size: glyph.size) }
            if onPath {
                closeBackgroundLayer.opacity = 1
                closeGlyphLayer.opacity = 1
            } else if appearing, animatesCloseChange {
                for layer in [closeBackgroundLayer, closeGlyphLayer] as [CALayer] {
                    Motion.tabs.set(layer, "opacity", to: Float(1), fade: .hover, from: Float(0))
                }
            }
        } else if onPath {
            closeBackgroundLayer?.opacity = 0
            closeGlyphLayer?.opacity = 0
        } else {
            removeCloseLayers()
        }
        setCloseButtonRect(closeRect, pill: bounds)

        if visibility.showsTitle {
            // The title spans to the trailing inset while it fits. A clipped
            // title uses the visible area as its rest width so middle
            // truncation and the trailing fade share the same edge; the x or
            // badge still overlays the trailing inset without hiding its tail.
            let titleX = iconFrame.maxX + m.iconTitleSpacing
            let span = max(0, bounds.width - m.contentTrailingInset - titleX)
            let lineHeight = ceil(titleFont.ascender - titleFont.descender + titleFont.leading)
            titleLayer.opacity = 1
            let titleEnd = closeRect.map { $0.minX - m.titleCloseSpacing } ?? (bounds.width - m.contentTrailingInset)
            // Leo 2026-11-05: "the button replaces the spinner on the top when you hover over it". A closable tab's
            // status holds the x's slot at rest, so the hovered x takes it with nothing else moving; an x shown at
            // rest (a narrow selected tab) keeps the status beside it.
            let statusSlot = hasStatusMark && item.isClosable && (closeRect == nil || visibility.closeReplacesStatus)
                ? statusSlotRect(pillWidth: bounds.width, midY: midY) : nil
            let visibleEnd: CGFloat
            if yielding, m.crowdedMarks == .onIcon {
                // The marks drew on the icon above; the trailing badges give the title their room.
                hideTrailingBadges()
                visibleEnd = titleEnd
            } else {
                visibleEnd = layoutTrailingMarks(titleX: titleX, titleEnd: titleEnd, midY: midY, onPath: onPath, statusSlot: statusSlot,
                                                 statusHidden: visibility.closeReplacesStatus,
                                                 animated: animatesCloseChange && !onPath && m.hoverCloseSwap != .instant,
                                                 statusOnly: yielding && m.crowdedMarks == .dropBadges)
            }
            // The marquee fades glyphs out across the icon-title gap.
            let textWidth = titleWidth()
            let visibleWidth = visibleEnd - titleX
            // Chrome's tab: never a "…"; a long title runs to the trailing end and fades there.
            let truncation = Self.titleTruncation(textWidth: textWidth, visibleWidth: visibleWidth)
            if titleLayer.truncation != truncation { titleLayer.truncation = truncation }
            let restWidth = span
            let geometry = TitleFadeGeometry(
                textWidth: textWidth, span: span, visibleWidth: visibleWidth,
                leadingPadding: m.iconTitleSpacing, trailingPadding: 0,
                // Keep the existing trailing fade for every clipped title;
                // the rest width above keeps the suffix inside that visible
                // area before the close button or badge.
                fadeWidth: m.titleFadeWidth,
                restWidth: restWidth,
                // The fade never ends on a fragment of a word's first glyph ("New Tab" read "New" and a tick).
                wordStarts: titleLayer.wordStarts
            )
            // A density's `tabTitleDrop` (Chrome's 1 pt: it centers the title over the shape and the toolbar's 1 pt
            // overlap, so its baseline sits 19 pt under a 28 pt shape's top, Helium's 18).
            let drop = Metrics.densityToken("tabTitleDrop") ?? 0
            // The capitals center on the pill's middle, the icon's center, at every density (Lucas 2026-11-15: "vertically
            // aligned with the icon always"): the baseline half a cap height under it, on the pixel grid, and the layer
            // draws it one pixel-rounded ascender under its top.
            let baseline = pixel(midY + titleFont.capHeight / 2 + drop)
            let frame = CGRect(x: pixel(titleX), y: baseline - pixel(titleFont.ascender), width: span, height: lineHeight)
            if onPath {
                pathTitle = TitleFade.Sample(geometry: geometry, frame: frame)
            } else {
                titleFade.apply(geometry, frame: frame, animated: animatesCloseChange)
            }
            // Leo 2026-11-23: "what? you guys still didnt merge stuff for fixing this..." (a 1-2 px sliver of a
            // clipped title beside the icon). Marks that leave the title less than ~3 characters hide it: the icon
            // alone, never a sliver. A title shorter than that (an "A") still shows.
            //
            // Leo 2026-11-27: "ok why dont your tabs have any names/letters showing up? that intentional?". A crowded
            // agent tab's status, machine and presence marks took all of its title room, so the title hid. The marks
            // give way first (`metrics.crowdedMarks`, by default onto the icon) when that leaves the title its minimum.
            let minTitle = min(textWidth, m.titleFloor(fontSize: titleFont.pointSize))
            if visibleWidth < minTitle {
                if !yielding, m.crowdedMarks != .trailing, visibleEnd < titleEnd - 0.5, titleEnd - titleX >= minTitle {
                    layoutParts(slotWidth: slotWidth, onPath: onPath, form: form, yielding: true)
                    return
                }
                titleLayer.opacity = 0
            }
        } else {
            titleLayer.opacity = 0
            hideTrailingBadges()
            if onPath {
                pathTitle = nil
            } else {
                titleFade.stopMarquee(animated: false)
                titleLayer.mask = nil
            }
        }
    }

    /// Hides the badges a titled tab draws beside its title (they have no place on the icon).
    func hideTrailingBadges() {
        for badge in [machineLayer, machineIconLayer, presenceLayer, audioLayer, audioBackgroundLayer] { badge?.opacity = 0 }
        if let profileLayer {
            profileLayer.removeAnimation(forKey: "opacity")
            profileLayer.removeAnimation(forKey: "position")
            profileLayer.opacity = 0
        }
        if let countPillLayer {
            countPillLayer.removeAnimation(forKey: "opacity")
            countPillLayer.opacity = 0
        }
    }

    private func titleWidth() -> CGFloat {
        let title = displayTitle
        if let measuredTitle, measuredTitle.0 == title { return measuredTitle.1 }
        let width = ceil((title as NSString).size(withAttributes: [.font: titleFont]).width)
        measuredTitle = (title, width)
        return width
    }
}
