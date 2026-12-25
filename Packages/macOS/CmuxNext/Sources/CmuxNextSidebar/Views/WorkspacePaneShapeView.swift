import AppKit
import CmuxNextDesign
import CmuxNextIcons
import CmuxNextWakeups

/// The hover card's miniature of a workspace's splits (``SidebarPaneShape``): one rounded tile per pane at its
/// real share of the screen showing the pane's front tab as it last looked (``SidebarTabThumbnails``, #51768), the
/// focused pane outlined in the accent. Until a tab has a picture (a chat never on screen since launch, a blank or
/// loading page, a shell showing only its prompt) its tile says what it is: its icon, title and folder or host.
/// Leo 2026-11-22 (ask-890db939a2): "i have this layout. so. the preview should be able to depict that."
///
/// While the card shows, its pictures refresh every ``SidebarTabThumbnails/refreshInterval``; a tile keeps its picture until a newer one
/// lands, so it never flashes back to the mark.
///
/// Leo 2026-11-27 (ask-41ab071a20): "this hover preview is a bit shit". The 64 pt strip was 3.4:1 against a
/// screen near 1.6:1, so a tile showed a sliver from each pane's top: a terminal's oldest lines rather than its prompt,
/// and a chat's header at a size nobody can read. ``Style`` holds the gallery's answers; ``Style/chosen`` is the default.
final class WorkspacePaneShapeView: NSView {
    /// How the miniature is drawn: its height, which end of a pane a tile keeps, and whether a chat shows words.
    struct Style: Hashable, Sendable {
        /// Which part of a pane's picture a cropped tile keeps.
        enum Anchor: Hashable, Sendable {
            /// Every picture from its top (the strip before 2026-11-29).
            case top
            /// Each kind's newest end: a terminal's and a chat's bottom (the prompt, the latest reply), a page's top.
            case newest
        }

        var name: String
        /// The miniature's height; its width is the card's text column.
        var height: CGFloat
        var anchor: Anchor
        /// A chat's tile says its title and folder instead of a picture of its transcript too small to read (the same
        /// call #64979 made for the tab strip's card).
        var chatsInWords: Bool

        /// The strip before 2026-11-29: 64 pt, every picture from its top, chats pictured.
        static let strip = Style(name: "Strip 64 pt, top of each pane (before)", height: 64, anchor: .top, chatsInWords: false)
        /// The screen's own shape at the text column (16:10 of 216 pt).
        static let screen = Style(name: "Screen-shaped 135 pt, newest end", height: 135, anchor: .newest, chatsInWords: false)
        /// The strip's height, but each pane's newest end and chats in words.
        static let compactWords = Style(name: "Strip 64 pt, newest end, chats in words", height: 64, anchor: .newest, chatsInWords: true)
        /// Tall enough that a pane in a two-by-two split still reads as its screen, chats in words.
        static let chosen = Style(name: "96 pt, newest end, chats in words · chosen", height: 96, anchor: .newest, chatsInWords: true)

        static let variants: [Style] = [.strip, .screen, .compactWords, .chosen]
    }

    var style = Style.chosen {
        didSet {
            guard style != oldValue else { return }
            invalidateIntrinsicContentSize()
            needsDisplay = true
        }
    }

    static let gap: CGFloat = 3
    static let cornerRadius: CGFloat = 4
    static let markSize: CGFloat = 12
    /// The size pictures are asked at: a tile is at most the card's text column wide, at 2x.
    static let pictureSize = CGSize(width: 640, height: 400)

    var shape: SidebarPaneShape? {
        didSet {
            guard shape != oldValue else { return }
            isHidden = shape == nil
            needsDisplay = true
            setAccessibilityLabel(shape.map { Self.accessibilityText($0) })
        }
    }

    /// What a tile with no picture says, by its pane's front tab (``label(for:)``).
    var labels: [TabID: Label] = [:] {
        didSet { if labels != oldValue { needsDisplay = true } }
    }

    /// A pictureless tile's text: its tab's icon, title and a second line (a folder, a page's host).
    struct Label: Equatable {
        var icon: IconName
        var title: String
        var detail: String?
    }

    /// Where the tiles' pictures come from: the hover card controller's store (a test's own).
    var thumbnails = SidebarTabThumbnails()
    /// The next refresh while the card shows; one-shot, scheduled again by each refresh.
    private let refreshTimer = DemandTimer(owner: "sidebar.hover-card.pane-pictures")

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: style.height) }

    init() {
        super.init(frame: .zero)
        isHidden = true
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityIdentifier("cmux.sidebar.hoverCard.paneShape")
    }

    nonisolated deinit { refreshTimer.cancel() }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: Pictures

    /// Asks for each tile's newest picture now and keeps asking while the card shows (the card calls this on each
    /// show). The last pictures draw meanwhile.
    func refreshThumbnails() {
        guard let shape, thumbnails.provider != nil else { return stopRefreshing() }
        for tab in pictured(shape) {
            Task { [weak self, thumbnails] in  // task-owner: one bounded picture request; a closed card ignores it
                if await thumbnails.refresh(tab, maxPixelSize: Self.pictureSize) { self?.needsDisplay = true }
            }
        }
        // hover-timing: picture refresh cadence while the card shows, not a delay
        refreshTimer.scheduleIfIdle(after: thumbnails.refreshInterval) { @MainActor [weak self] in self?.refreshTick() }
    }

    /// The front tabs whose tiles show pictures: every one, but a chat's under ``Style/chatsInWords``.
    func pictured(_ shape: SidebarPaneShape) -> [TabID] {
        guard style.chatsInWords else { return shape.tabs }
        var seen = Set<TabID>()
        return shape.frames(in: .zero, gap: 0).compactMap { $0.pane.kind == .harness ? nil : $0.pane.tab }.filter { seen.insert($0).inserted }
    }

    /// The picture pane `pane`'s tile shows, when it has one.
    private func picture(for pane: SidebarPaneShape.Pane) -> CGImage? {
        if style.chatsInWords, pane.kind == .harness { return nil }
        return pane.tab.flatMap { thumbnails.image(for: $0) }
    }

    /// The picture tile `index` shows, when it has one (tests).
    func thumbnail(ofTile index: Int) -> CGImage? {
        guard let panes = shape?.frames(in: .zero, gap: 0), panes.indices.contains(index) else { return nil }
        return picture(for: panes[index].pane)
    }

    /// What `tab`'s tile says while it has no picture: a chat's or terminal's title over its folder, a page's title
    /// over its host, and a blank or loading page (no title, no host yet) as a New Tab, never an empty box.
    static func label(for tab: SidebarTab) -> Label {
        let title = tab.title.trimmingCharacters(in: .whitespacesAndNewlines)
        switch tab.kind {
        case .newTab:
            return Label(icon: tab.kind.icon, title: Strings.hoverCardNewTab)
        case .browser:
            let shown = title.isEmpty || title == "about:blank" ? tab.host ?? Strings.hoverCardNewTab : title
            return Label(icon: tab.kind.icon, title: shown, detail: tab.host == shown ? nil : tab.host)
        default:
            let detail = tab.folder ?? tab.branch
            return Label(icon: tab.kind.icon, title: title.isEmpty ? detail ?? "" : title, detail: title.isEmpty ? nil : detail)
        }
    }

    /// What tile `index` says while it has no picture (tests).
    func label(ofTile index: Int) -> Label? {
        guard let panes = shape?.frames(in: .zero, gap: 0), panes.indices.contains(index), let tab = panes[index].pane.tab else { return nil }
        return labels[tab]
    }

    private func refreshTick() {
        // A card put away (ordered out, hidden or closed) stops asking; its next show starts again.
        guard let window, window.isVisible, !isHiddenOrHasHiddenAncestor else { return stopRefreshing() }
        refreshThumbnails()
    }

    private func stopRefreshing() { refreshTimer.cancel() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { stopRefreshing() }
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let shape else { return }
        performWithTheme {
            let fill = Palette.textPrimary.withAlphaComponent(0.07)
            let edge = Palette.textPrimary.withAlphaComponent(0.16)
            let focus = Palette.accent
            let markTint = Palette.textSecondary.cgColor
            for (frame, pane) in shape.frames(in: bounds.insetBy(dx: 0.5, dy: 0.5), gap: Self.gap) {
                let path = NSBezierPath(roundedRect: frame, xRadius: Self.cornerRadius, yRadius: Self.cornerRadius)
                fill.setFill()
                path.fill()
                let picture = picture(for: pane)
                if let picture { Self.draw(picture, filling: frame, from: Self.edge(of: pane.kind, style.anchor), clippedTo: path) }
                (pane.focused ? focus : edge).setStroke()
                path.lineWidth = pane.focused ? 1.5 : 1
                path.stroke()
                guard picture == nil else { continue }
                if let label = pane.tab.flatMap({ labels[$0] }), !label.title.isEmpty, frame.width >= Self.labelMinWidth,
                   frame.height >= Self.labelMinHeight {
                    drawLabel(label, in: frame, clippedTo: path, tint: markTint)
                } else if let kind = pane.kind {
                    drawMark(kind.iconName, centeredIn: frame, tint: markTint)
                }
            }
        }
    }

    /// The smallest tile that says its tab's title; a smaller one shows its kind's mark only.
    static let labelMinWidth: CGFloat = 44
    static let labelMinHeight: CGFloat = 20
    static let labelInset: CGFloat = 5
    private static let truncatingParagraphStyle: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        return style
    }()

    /// A mark only where it fits with room around it, so a sliver of a pane reads as a pane, not a glyph.
    private func drawMark(_ icon: IconName, centeredIn frame: CGRect, tint: CGColor) {
        guard frame.width >= Self.markSize * 2, frame.height >= Self.markSize * 2 else { return }
        drawIcon(icon, in: CGRect(x: frame.midX - Self.markSize / 2, y: frame.midY - Self.markSize / 2, width: Self.markSize, height: Self.markSize), tint: tint)
    }

    private func drawIcon(_ icon: IconName, in mark: CGRect, tint: CGColor) {
        guard let image = CGImage.icon(icon, size: Self.markSize, scale: window?.backingScaleFactor ?? 2, tint: tint),
              let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        // The view is flipped; a CGImage draws bottom-up.
        context.translateBy(x: 0, y: mark.maxY + mark.minY)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: mark)
        context.restoreGState()
    }

    /// The tab's icon and title on the tile's first line, its detail under them where the tile has room.
    private func drawLabel(_ label: Label, in frame: CGRect, clippedTo path: NSBezierPath, tint: CGColor) {
        let inset = Self.labelInset
        let font = Typography.caption
        let line = ceil(font.ascender - font.descender + font.leading)
        let firstY = frame.minY + inset - 1
        drawIcon(label.icon, in: CGRect(x: frame.minX + inset, y: firstY + (line - Self.markSize) / 2, width: Self.markSize, height: Self.markSize), tint: tint)
        let textX = frame.minX + inset + Self.markSize + 4
        NSGraphicsContext.saveGraphicsState()
        path.addClip()
        (label.title as NSString).draw(with: CGRect(x: textX, y: firstY, width: max(0, frame.maxX - inset - textX), height: line),
                                       options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                       attributes: [.font: font, .foregroundColor: Palette.textPrimary, .paragraphStyle: Self.truncatingParagraphStyle])
        if let detail = label.detail, frame.height >= inset * 2 + line * 2 {
            (detail as NSString).draw(with: CGRect(x: frame.minX + inset, y: firstY + line, width: max(0, frame.width - inset * 2), height: line),
                                      options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                      attributes: [.font: font, .foregroundColor: Palette.textSecondary, .paragraphStyle: Self.truncatingParagraphStyle])
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    /// The edge of a pane's picture a cropped tile keeps.
    enum Edge: Hashable, Sendable { case top, bottom }

    /// A terminal's prompt and a chat's latest reply are at its bottom; a page's head is at its top.
    static func edge(of kind: SidebarWorkspaceKind?, _ anchor: Style.Anchor) -> Edge {
        guard anchor == .newest else { return .top }
        return kind == .browser || kind == nil ? .top : .bottom
    }

    /// Draws `image` over `frame`, scaled to fill it and kept to `edge`, clipped to the tile's rounded `path`. The
    /// view is flipped; a CGImage draws bottom-up.
    private static func draw(_ image: CGImage, filling frame: CGRect, from edge: Edge, clippedTo path: NSBezierPath) {
        guard let context = NSGraphicsContext.current?.cgContext, image.width > 0, image.height > 0 else { return }
        let rect = fillRect(for: CGSize(width: image.width, height: image.height), in: frame, from: edge)
        context.saveGState()
        path.addClip()
        context.interpolationQuality = .high
        context.translateBy(x: 0, y: rect.maxY + rect.minY)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: rect)
        context.restoreGState()
    }

    /// Where a picture of `size` draws to fill `frame` (flipped space): scaled to cover it, centered across, its
    /// `edge` on the frame's.
    static func fillRect(for size: CGSize, in frame: CGRect, from edge: Edge = .top) -> CGRect {
        guard size.width > 0, size.height > 0 else { return frame }
        let scale = max(frame.width / size.width, frame.height / size.height)
        let drawn = CGSize(width: size.width * scale, height: size.height * scale)
        let y = edge == .top ? frame.minY : frame.maxY - drawn.height
        return CGRect(x: frame.midX - drawn.width / 2, y: y, width: drawn.width, height: drawn.height)
    }

    func applyColors() { needsDisplay = true }

    /// "Panes: 3" for VoiceOver.
    static func accessibilityText(_ shape: SidebarPaneShape) -> String { Strings.paneCount(shape.paneCount) }
}
