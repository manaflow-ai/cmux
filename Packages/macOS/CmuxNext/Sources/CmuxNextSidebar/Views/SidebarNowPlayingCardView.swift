import AppKit
import CmuxNextDesign
import CmuxNextIcons
import CmuxNextWakeups

/// The Now Playing card in the bottom-left slot (cx-ouoxo): crisp album/video artwork on the left
/// with concentric corner radius, the clickable source site (`music.youtube.com` with jump icon),
/// title, and artist neatly laid out to its right, a clean top-right dismiss `×` clear of the
/// artwork, a full-width smooth scrubber with tabular elapsed/duration time labels, and centered
/// transport controls with Picture in Picture (only when supported) and level bars below.
/// It sits on the sidebar cards' themed glass (``CardSurfaceView``, taking the theme's glass tint).
final class SidebarNowPlayingCardView: NSView {
    var onCommand: ((SidebarNowPlayingCommand) -> Void)?
    /// The x: the slot sends ``SidebarIntent/hideNowPlayingCard``.
    var onClose: (() -> Void)?
    /// The right-click menu (the App's, from the action catalog's `nowPlayingCard` placements).
    var menuProvider: (() -> NSMenu?)?
    let closeButton = SidebarIconButton(icon: .actionClose, pointSize: { 9 }, label: SidebarNowPlayingCardView.closeLabel)
    /// Clickable header hit target (artwork + source + track info) that jumps to the playing tab.
    let revealButton = SidebarNowPlayingRevealButton()
    /// Subtle external-jump glyph beside the source host when the playing tab can be focused.
    let revealIconView = DecorativeImageView()
    /// The pointer is on the card: its x shows.
    private(set) var isHovered = false
    /// The pointer is over the clickable header/source region.
    private(set) var isRevealHovered = false
    private var hoverArea: NSTrackingArea?
    private(set) var nowPlaying: SidebarNowPlaying?
    let surface = CardSurfaceView()
    let artworkView = DecorativeImageView()
    let siteLabel = ChromeLabel(labelWithString: "")
    let titleLabel = ChromeLabel(labelWithString: "")
    let artistLabel = ChromeLabel(labelWithString: "")
    let scrubber = SidebarNowPlayingScrubber()
    let previousButton = SidebarIconButton(icon: .mediaPrevious, label: "")
    let playPauseButton = SidebarIconButton(icon: .mediaPlay, label: "")
    let levels = SidebarNowPlayingLevels()
    let nextButton = SidebarIconButton(icon: .mediaNext, label: "")
    /// The hairline between the transport and Picture in Picture.
    let controlsDivider = NSView()
    let pictureInPictureButton = SidebarIconButton(icon: .sitePermissionAutopictureinpicture, label: "")
    /// The artwork data `artworkView` shows, so a report with the same art does not decode it again.
    private var shownArtwork: Data?

    override init(frame: NSRect) {
        super.init(frame: frame)
        addSubview(surface)
        artworkView.imageScaling = .scaleProportionallyUpOrDown
        artworkView.wantsLayer = true
        artworkView.layer?.masksToBounds = true
        revealIconView.imageScaling = .scaleProportionallyDown
        revealIconView.setAccessibilityElement(false)
        controlsDivider.wantsLayer = true
        for label in [siteLabel, titleLabel, artistLabel] {
            label.lineBreakMode = .byTruncatingTail
            label.maximumNumberOfLines = 1
            label.setAccessibilityElement(false)
        }
        // Order: surface first, visual header views, revealButton over header, then closeButton & interactive controls on top.
        for view in [artworkView, siteLabel, revealIconView, titleLabel, artistLabel, revealButton,
                     levels, scrubber, previousButton, playPauseButton, nextButton,
                     controlsDivider, pictureInPictureButton, closeButton] as [NSView] {
            addSubview(view)
        }
        closeButton.isHidden = true
        closeButton.alphaValue = 0
        revealButton.isHidden = true
        revealIconView.isHidden = true
        revealButton.target = self
        revealButton.action = #selector(revealPressed)
        revealButton.onHoverChanged = { [weak self] hovered in
            guard let self, self.isRevealHovered != hovered else { return }
            self.isRevealHovered = hovered
            self.applyColors()
        }
        for button in [previousButton, playPauseButton, nextButton, pictureInPictureButton, closeButton] { button.showsLabelToolTip = false }
        closeButton.onPress = { [weak self] in self?.onClose?() }
        previousButton.onPress = { [weak self] in self?.onCommand?(.previous) }
        playPauseButton.onPress = { [weak self] in self?.onCommand?(.playPause) }
        nextButton.onPress = { [weak self] in self?.onCommand?(.next) }
        pictureInPictureButton.onPress = { [weak self] in self?.onCommand?(.pictureInPicture) }
        scrubber.onSeek = { [weak self] seconds in self?.onCommand?(.seek(seconds)) }
        for (view, control) in [(previousButton, "previous"), (playPauseButton, "playPause"), (nextButton, "next"),
                                (pictureInPictureButton, "pictureInPicture"), (scrubber, "scrubber"),
                                (revealButton, "reveal")] as [(NSView, String)] {
            view.setAccessibilityIdentifier("cmux.sidebar.nowPlaying.\(control)")
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier("cmux.sidebar.nowPlaying")
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    nonisolated override var isFlipped: Bool { true }

    @objc private func revealPressed() {
        guard nowPlaying?.canReveal == true else { return }
        onCommand?(.reveal)
    }

    func configure(_ nowPlaying: SidebarNowPlaying?) {
        guard nowPlaying != self.nowPlaying else { return }
        self.nowPlaying = nowPlaying
        guard let nowPlaying else {
            isHidden = true
            scrubber.show(nil)
            // A card that comes back starts without its x until the pointer moves onto it.
            isHovered = false
            isRevealHovered = false
            revealButton.isHidden = true
            revealIconView.isHidden = true
            setHoverShown(closeButton, false, fades: false)
            return
        }
        siteLabel.stringValue = nowPlaying.site
        siteLabel.isHidden = nowPlaying.site.isEmpty
        titleLabel.stringValue = nowPlaying.title
        artistLabel.stringValue = nowPlaying.artist
        artistLabel.isHidden = nowPlaying.artist.isEmpty
        let labels = nowPlaying.labels
        playPauseButton.icon = nowPlaying.isPlaying ? .mediaPause : .mediaPlay
        playPauseButton.label = nowPlaying.isPlaying ? labels.pause : labels.play
        previousButton.label = labels.previous
        nextButton.label = labels.next
        previousButton.isEnabled = nowPlaying.canPrevious
        nextButton.isEnabled = nowPlaying.canNext
        pictureInPictureButton.isHidden = !nowPlaying.canPictureInPicture
        controlsDivider.isHidden = !nowPlaying.canPictureInPicture
        pictureInPictureButton.label = nowPlaying.isPictureInPicture ? labels.exitPictureInPicture : labels.pictureInPicture
        revealButton.isHidden = !nowPlaying.canReveal
        let revealTip = labels.reveal.isEmpty ? nowPlaying.site : labels.reveal
        revealButton.toolTip = nowPlaying.canReveal && !revealTip.isEmpty ? revealTip : nil
        revealButton.setAccessibilityLabel(revealTip)
        revealIconView.isHidden = !(nowPlaying.canReveal && !nowPlaying.site.isEmpty)
        levels.show(playing: nowPlaying.isPlaying)
        if nowPlaying.artwork != shownArtwork {
            shownArtwork = nowPlaying.artwork
            artworkView.image = nowPlaying.artwork.flatMap(NSImage.init(data:))
        }
        artworkView.isHidden = artworkView.image == nil
        setAccessibilityLabel([nowPlaying.title, nowPlaying.artist, nowPlaying.site].filter { !$0.isEmpty }.joined(separator: ", "))
        scrubber.show(nowPlaying)
        applyColors()
        needsLayout = true
    }

    static var closeLabel: String {
        String(localized: "sidebar.nowPlaying.close", defaultValue: "Hide Media Card", bundle: .localizedModule)
    }

    /// Shows the x while the pointer is on the card, with the hover-reveal fade (instant under Reduce Motion).
    func setHovered(_ hovered: Bool) {
        guard hovered != isHovered else { return }
        isHovered = hovered
        if !hovered { isRevealHovered = false }
        setHoverShown(closeButton, hovered && nowPlaying != nil, fades: window != nil)
        applyColors()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        keepVisibleRectTrackingArea(&hoverArea, options: [.mouseEnteredAndExited, .activeInActiveApp])
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        setHovered(true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        setHovered(false)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        NSMenu.withoutSystemItems(menuProvider?() ?? super.menu(for: event))
    }

    /// Every card's padding and corner (``Metrics/cardPadding``, ``Metrics/cardCornerRadius``; #49579).
    private static var padding: CGFloat { Metrics.cardPadding }
    /// The header's height at least: the artwork never shrinks below it.
    private static let headerMinimum: CGFloat = 44
    /// The controls row's height: 32 pt, or a control's side where a large glyph needs more.
    private static var rowHeight: CGFloat { max(32, controlSide(glyph: glyphSide)) }
    /// About how large a control's hit box is; ``controlSide(glyph:)`` makes the exact side.
    private static let controlTarget: CGFloat = 24
    private static let revealIconSide: CGFloat = 10

    /// The side every transport control's glyph draws at: the icon size a sidebar icon button takes.
    static var glyphSide: CGFloat { .iconRowSize(forLabelPointSize: Metrics.smallIconSize) }

    /// A control's square hit box for `glyph`: the glyph plus the same whole-point inset on each side.
    static func controlSide(glyph: CGFloat) -> CGFloat {
        glyph + 2 * max(Metrics.space1, ((controlTarget - glyph) / 2)).rounded(.up)
    }

    /// The site, title and artist lines' height for `nowPlaying`.
    private static func textHeight(site: Bool, artist: Bool) -> CGFloat {
        let caption = ceil(Typography.cardBody.boundingRectForFont.height)
        let title = ceil(Typography.cardTitle.boundingRectForFont.height)
        return (site ? caption + Metrics.space1 : 0) + title + (artist ? caption : 0)
    }

    /// The card's height for `nowPlaying` at the sidebar's width.
    static func height(for nowPlaying: SidebarNowPlaying) -> CGFloat {
        let header = max(headerMinimum, textHeight(site: !nowPlaying.site.isEmpty, artist: !nowPlaying.artist.isEmpty))
        let scrub = nowPlaying.canSeek ? SidebarNowPlayingScrubber.height + Metrics.space1 : 0
        return padding + header + Metrics.space2 + scrub + rowHeight + padding
    }

    override func layout() {
        super.layout()
        let b = bounds, pad = Self.padding
        place(surface, b)
        surface.cornerRadius = Metrics.cardCornerRadius
        let bodyFont = Typography.cardBody, titleFont = Typography.cardTitle
        if siteLabel.font != bodyFont { siteLabel.font = bodyFont }
        if titleLabel.font != titleFont { titleLabel.font = titleFont }
        if artistLabel.font != bodyFont { artistLabel.font = bodyFont }
        let close = Self.closeSide
        // Top-trailing dismiss x, concentric with the card's corner and clear of the left artwork.
        let corner = Metrics.cornerControl(outerRadius: surface.cornerRadius, side: close)
        place(closeButton, corner.topTrailingFrame(side: close, in: b, flipped: true))
        let closeFrame = closeButton.frame
        if closeButton.concentricRadius != corner.childRadius { closeButton.concentricRadius = corner.childRadius }

        let site = !siteLabel.isHidden, artist = !artistLabel.isHidden
        let textH = Self.textHeight(site: site, artist: artist)
        let header = max(Self.headerMinimum, textH)
        // Crisp square artwork on the leading (left) side, inset by cardPadding with concentric radius.
        let art = artworkView.isHidden ? 0 : min(header, max(0, (b.width - 2 * pad) / 3))
        if art > 0 {
            let artY = pad + max(0, (header - art) / 2).rounded()
            place(artworkView, NSRect(x: pad, y: artY, width: art, height: art))
            let artRadius = max(Metrics.space1, surface.cornerRadius - pad)
            if artworkView.layer?.cornerRadius != artRadius { artworkView.layer?.cornerRadius = artRadius }
            let bw = Metrics.lineWidth(1)
            if artworkView.layer?.borderWidth != bw { artworkView.layer?.borderWidth = bw }
        } else {
            place(artworkView, .zero)
        }
        let textX = art > 0 ? pad + art + Metrics.space2 : pad
        let fullTextWidth = max(0, b.width - textX - pad), topClearWidth = max(0, closeFrame.minX - Metrics.space1 - textX)
        let caption = ceil(bodyFont.boundingRectForFont.height), title = ceil(titleFont.boundingRectForFont.height)
        var y = pad + max(0, (header - textH) / 2)
        if site {
            let showIcon = !revealIconView.isHidden
            let iconSpace = showIcon ? Self.revealIconSide + Metrics.space1 : 0
            let measuredSite = min(max(0, topClearWidth - iconSpace), ceil(siteLabel.fittingSize.width))
            place(siteLabel, NSRect(x: textX, y: y, width: measuredSite, height: caption))
            if showIcon {
                let iconY = y + ((caption - Self.revealIconSide) / 2).rounded()
                place(revealIconView, NSRect(x: siteLabel.frame.maxX + Metrics.space1, y: iconY, width: Self.revealIconSide, height: Self.revealIconSide))
            } else {
                place(revealIconView, .zero)
            }
            y += caption + Metrics.space1
            place(titleLabel, NSRect(x: textX, y: y, width: fullTextWidth, height: title))
        } else {
            place(siteLabel, .zero); place(revealIconView, .zero)
            place(titleLabel, NSRect(x: textX, y: y, width: topClearWidth, height: title))
        }
        place(artistLabel, NSRect(x: textX, y: titleLabel.frame.maxY, width: fullTextWidth, height: caption))
        place(revealButton, revealButton.isHidden ? .zero : NSRect(x: pad, y: pad, width: max(0, closeFrame.minX - Metrics.space1 - pad), height: header))

        y = pad + header + Metrics.space2
        if nowPlaying?.canSeek == true {
            place(scrubber, NSRect(x: pad, y: y, width: max(0, b.width - 2 * pad), height: SidebarNowPlayingScrubber.height))
            y += SidebarNowPlayingScrubber.height + Metrics.space1
        } else {
            place(scrubber, .zero)
        }
        // Previous, Play or Pause and Next centered on the card, so Play keeps its place for every
        // source; the divider and Picture in Picture follow Next, and the level bars close the row.
        let glyph = Self.glyphSide, control = Self.controlSide(glyph: glyph), gap = Metrics.space2.rounded(.up), wide = Metrics.space3.rounded(.up)
        let row = Self.rowHeight, center = y + row / 2, controlY = (center - control / 2).rounded(), inset = (control - glyph) / 2
        var x = max(0, ((b.width - (3 * control + 2 * gap)) / 2).rounded())
        for button in [previousButton, playPauseButton, nextButton] {
            place(button, NSRect(x: x, y: controlY, width: control, height: control))
            x += control + gap
        }
        x += wide - gap
        let line = Metrics.lineWidth(1)
        place(controlsDivider, NSRect(x: x.rounded(), y: controlY + inset, width: line, height: glyph))
        x = x.rounded() + line + wide
        place(pictureInPictureButton, NSRect(x: x.rounded(), y: controlY, width: control, height: control))
        let levelsWidth = SidebarNowPlayingLevels.width, levelsX = (b.width - pad - levelsWidth).rounded()
        let controlsEnd = (pictureInPictureButton.isHidden ? nextButton : pictureInPictureButton).frame.maxX + gap
        place(levels, levelsX < controlsEnd ? .zero : NSRect(x: levelsX, y: controlY + inset, width: levelsWidth, height: glyph))
    }

    private static let closeSide: CGFloat = 18
    private func place(_ view: NSView, _ rect: NSRect) { if view.frame != rect { view.frame = rect } }

    private func applyColors() {
        performWithTheme {
            let linkHighlight = isRevealHovered && nowPlaying?.canReveal == true
            siteLabel.textColor = linkHighlight ? Palette.textPrimary : Palette.textSecondary
            titleLabel.textColor = Palette.textPrimary
            artistLabel.textColor = Palette.textSecondary
            artworkView.layer?.borderColor = Palette.separator.cgColor
            controlsDivider.layer?.backgroundColor = Palette.separator.cgColor
            if !revealIconView.isHidden {
                if revealIconView.image == nil { revealIconView.image = NSImage.icon(.linkExternal, size: Self.revealIconSide) }
                revealIconView.contentTintColor = linkHighlight ? Palette.textPrimary : Palette.textSecondary
            }
            // A floating video lights its button in the accent, as a toggle that is on.
            pictureInPictureButton.tintOverride = nowPlaying?.isPictureInPicture == true ? Palette.accentFill : nil
            scrubber.applyColors()
        }
        levels.applyColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
        surface.needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
        scrubber.show(nowPlaying)
    }
}

/// Transparent hit button over the Now Playing card's header (artwork + source + track info) that
/// jumps to the playing tab while keeping the standard arrow cursor and forwarding right-clicks to
/// the card's context menu.
final class SidebarNowPlayingRevealButton: NSButton {
    var onHoverChanged: ((Bool) -> Void)?
    private var hoverArea: NSTrackingArea?

    override init(frame: NSRect) {
        super.init(frame: frame)
        isBordered = false
        title = ""
        bezelStyle = .regularSquare
        setButtonType(.momentaryChange)
        if let cell = cell as? NSButtonCell {
            cell.highlightsBy = []
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        keepVisibleRectTrackingArea(&hoverArea, options: [.mouseEnteredAndExited, .activeInActiveApp])
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onHoverChanged?(false)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        NSMenu.withoutSystemItems(superview?.menu(for: event))
    }
}
