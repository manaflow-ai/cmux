import AppKit
import CmuxNextDesign
import QuartzCore

/// Chrome 156's omnibox popup frame (`RoundedOmniboxResultsFrame` around the WebUI rows): one rounded rectangle
/// (radius 16) that reaches 5 above the bar and 6 past each side, with the bar showing through a cut-out in its top
/// part, then 40 pt rows and 10 under the last, and one shadow around the whole frame (`OmnibarStyle.ChromePopup`).
/// With the toolbar at the bottom of its pane (`upward`) the rows sit above the bar, in a card rounded on every corner.
/// It draws on the window's overlay host in the `.pane` layer, clipped to
/// the browser pane (plans/cmux-next/overlay-host.md), so it stays above
/// Chromium page windows without a panel of its own and never takes key
/// status from the field being edited.
///
/// The omnibar state machine decides the selected row (the keyboard's: field text, Enter, Up and Down). The pointer
/// only draws a hover fill, as Chrome's `:hover` does, and reports itself so new rows never move under it.
final class OmniboxSuggestionPanel {
    var onPick: ((Int, NSEvent.ModifierFlags) -> Void)?
    /// Pointer over row (nil: left the rows), in screen points.
    var onHover: ((Int?, CGPoint) -> Void)?

    private let content = SuggestionCardView()
    private var rows: [SuggestionRowView] = []
    private(set) var overlay: OverlayHandle?
    /// The row under the pointer (drawn with the hover fill; never the selection).
    private var hovered: Int?
    /// The bar's window rect the card was last placed at, and on which side,
    /// so a later layout can tell whether the card must move (`follow`).
    private var placedAnchor: NSRect?
    private var placedUpward = false
    /// The card top's reach it was placed with (`OmnibarStyle.cardTopOutset`): the bar's tab strip can come or go in place.
    private var placedReach: CGFloat = 0

    var isVisible: Bool { overlay.map { !$0.isDismissed } ?? false }

    /// The card view (tests draw it).
    var cardView: NSView { content.card }

    /// Row views made so far (tests: typing reuses them).
    private(set) var rowViewsMade = 0

    /// Site icons for page rows (`AddressBarView.rowFavicon`).
    var faviconSource: ((URL) async -> NSImage?)? {
        didSet { rows.forEach { $0.faviconSource = faviconSource } }
    }

    /// Shows `suggestions` under `anchor` (the bar), or above it when `upward`, clipped to `pane`.
    /// Rows already on the card take the new matches in place, so typing
    /// never rebuilds the card (no flash, hover tracking kept); only a
    /// longer list adds rows and a shorter one removes the extra ones.
    func show(_ suggestions: [BrowserSuggestion], highlighted: Int?, input: String = "", at anchor: NSView, upward: Bool = false, pane: NSView, in window: NSWindow) {
        let count = rows.count
        // A removed row sends no exit: its hover goes with it.
        if let hovered, hovered >= suggestions.count { self.hovered = nil }
        if count > suggestions.count {
            rows[suggestions.count...].forEach { $0.removeFromSuperview() }
            rows.removeLast(count - suggestions.count)
        }
        for (index, suggestion) in suggestions.enumerated() {
            if index < rows.count {
                rows[index].show(suggestion, input: input)
            } else {
                let row = SuggestionRowView(suggestion: suggestion, faviconSource: faviconSource)
                row.show(suggestion, input: input)
                rowViewsMade += 1
                row.onClick = { [weak self] flags in self?.onPick?(index, flags) }
                row.onPointer = { [weak self] inside, pointer in
                    guard let self else { return }
                    // Leaving one row for the next keeps the pointer on the card: the next row's entry takes the
                    // highlight. Clearing it in between flashed the keyboard's row (Lucas 2026-11-14). Only leaving the
                    // card clears the hover.
                    // The fill is this row's own: it goes as the pointer leaves the row, also into the card's empty
                    // bands (the gap under the bar, the trailing margin, the bottom padding).
                    if inside { self.setHovered(index) } else if self.hovered == index { self.setHovered(nil) }
                    if !inside, self.cardContains(screenPoint: pointer) { return }
                    self.onHover?(inside ? index : nil, pointer)
                }
                rows.append(row)
                content.card.addSubview(row)
            }
            rows[index].isHighlighted = index == highlighted
            rows[index].isHovered = index == hovered
        }
        if rows.count != count { content.setAccessibilityRows(rows) }
        place(at: anchor, upward: upward, pane: pane, in: window)
    }

    /// Draws the hover fill on `index` only (nil: the pointer left the card).
    private func setHovered(_ index: Int?) {
        hovered = index.flatMap { rows.indices.contains($0) ? $0 : nil }
        for (offset, row) in rows.enumerated() { row.isHovered = offset == hovered }
    }

    /// Whether `point` (screen coordinates) is on the card.
    private func cardContains(screenPoint point: CGPoint) -> Bool {
        let card = content.card
        guard let window = card.window else { return false }
        return window.convertToScreen(card.convert(card.bounds, to: nil)).contains(point)
    }

    /// Sizes the card and its rows to `anchor` (the bar) and puts it under
    /// it (above it when `upward`): presented when it is not on screen, else moved in place.
    private func place(at anchor: NSView, upward: Bool, pane: NSView, in window: NSWindow) {
        let anchorRect = anchor.convert(anchor.bounds, to: nil)
        placedAnchor = anchorRect
        placedUpward = upward
        let outset = OmnibarStyle.cardSideOutset
        let rowHeight = OmnibarStyle.rowHeight
        // Chrome: 5 between the bar and the first row, 40 per row, 10 under the last (above the bar: the 10 on the far
        // side, the 5 next to the bar).
        let nearGap = OmnibarStyle.cardGapUnderBar, farPadding = OmnibarStyle.cardBottomPadding
        let cardHeight = nearGap + CGFloat(rows.count) * rowHeight + farPadding
        let cardWidth = anchorRect.width + 2 * outset
        // The frame's top part: 5 above the bar and 6 past each side, around a cut-out where the bar paints the same
        // fill (rounded_omnibox_results_frame.cc: the bar shows through a hole the size of the location bar).
        let topReach = OmnibarStyle.cardTopOutset(bar: anchor)
        placedReach = topReach
        let ring = !upward
        let ringHeight = ring ? anchorRect.height + topReach : 0
        content.setFrameSize(NSSize(width: cardWidth, height: cardHeight + ringHeight))
        content.cardFrame = NSRect(x: 0, y: 0, width: cardWidth, height: cardHeight)
        content.ringFrame = ring ? NSRect(x: 0, y: cardHeight, width: cardWidth, height: ringHeight) : .zero
        content.ringHole = ring ? NSRect(x: outset, y: cardHeight, width: anchorRect.width, height: anchorRect.height) : .zero
        content.opensUpward = upward
        // Rows span the frame from its leading edge (flat there) to 16 before its trailing edge.
        let firstTop = cardHeight - (upward ? farPadding : nearGap)
        for (index, row) in rows.enumerated() {
            row.frame = NSRect(x: 0, y: firstTop - CGFloat(index + 1) * rowHeight,
                               width: max(0, cardWidth - OmnibarStyle.rowTrailingMargin), height: rowHeight)
        }
        content.needsLayout = true
        // The card takes the omnibar's theme scope (its room or workspace).
        anchor.themeScope.fullStrength.root(content)

        let origin = NSRect(x: anchorRect.minX - outset, y: upward ? anchorRect.maxY : anchorRect.minY - cardHeight,
                            width: cardWidth, height: cardHeight + ringHeight)
        var clip = pane.convert(pane.bounds, to: nil)
        // The ring reaches up to 5 above the bar, and Chrome's key shadow past it: the clip takes both, never past the
        // window's content (a popup window's bar sits right under its title bar: no reach, no shadow there).
        if ring, let content = window.contentView {
            let top = min(origin.maxY + OmnibarStyle.popup(OmnibarStyle.ChromePopup.keyShadow.blur), content.convert(content.bounds, to: nil).maxY)
            clip.size.height = max(clip.height, top - clip.minY)
        }
        // Only the rows take the pointer: the ring and its cut-out leave clicks to the bar and the tabs.
        let mouseRect = content.cardFrame
        if let overlay, !overlay.isDismissed, content.window?.parent === window {
            overlay.update(paneClip: clip)
            overlay.update(anchor: origin, modalRegion: nil, mouseRect: mouseRect)
            return
        }
        overlay?.dismiss()
        var options = OverlayOptions(kind: .attached, anchor: origin, layer: .pane(clip: clip))
        options.mouseRect = mouseRect
        // Chrome fades its popup in over 82 ms (`MotionFade.omniboxPopup`).
        options.keepsContentAlpha = true
        content.alphaValue = 0
        let handle = WindowOverlayHost.host(for: window).present(content, options: options)
        Motion.overlays.animate(.omniboxPopup, in: content) { content.animator().alphaValue = 1 }
        handle.onDismiss = { [weak self, weak handle] in
            if self?.overlay === handle { self?.overlay = nil }
        }
        overlay = handle
    }

    /// Moves and resizes the open card when `anchor` moved since it was
    /// placed (a window resize, or a toolbar render that lands after the
    /// rows), or its reach to the tabs changed. The row views stay, so a hovered row keeps its tracking.
    func follow(at anchor: NSView, upward: Bool = false, pane: NSView, in window: NSWindow) {
        guard isVisible, let placedAnchor, anchor.convert(anchor.bounds, to: nil) != placedAnchor || upward != placedUpward
                || OmnibarStyle.cardTopOutset(bar: anchor) != placedReach else { return }
        place(at: anchor, upward: upward, pane: pane, in: window)
    }

    func highlight(_ index: Int?) {
        var changed = false
        for (offset, row) in rows.enumerated() {
            changed = changed || row.isHighlighted != (offset == index)
            row.isHighlighted = offset == index
        }
        if changed {
            NSAccessibility.post(element: content.card, notification: .selectedChildrenChanged)
        }
    }

    /// Rows on screen (tests).
    var rowViews: [SuggestionRowView] { rows }

    /// Takes the card off the window at once, as Chromium closes its popup: a card that faded out kept the old rows on
    /// screen under a field that no longer matched them (Lawrence 2026-11-23: Option-Backspace emptied the field and the
    /// old row stayed for four frames). Only opening fades (`MotionFade.omniboxPopup`). The rows stay for the next show.
    func dismiss() {
        let presented = overlay
        overlay = nil
        placedAnchor = nil
        hovered = nil
        presented?.dismiss()
    }
}

/// Transparent panel content holding the card layer and its shadow.
final class SuggestionCardListView: NSView {
    private var accessibilityRows: [SuggestionRowView] = []

    func setAccessibilityRows(_ rows: [SuggestionRowView]) {
        accessibilityRows = rows
    }

    override func accessibilitySelectedChildren() -> [Any]? {
        accessibilityRows.filter { $0.isAccessibilitySelected() }
    }
}

final class SuggestionCardView: NSView {
    let card = SuggestionCardListView()
    var cardFrame: NSRect = .zero { didSet { needsLayout = true } }
    /// The part of the card above the rows, around the bar (zero when the card opens upward or has no outset): its top
    /// corners rounded as the card's, `ringHole` (the bar) cut out.
    var ringFrame: NSRect = .zero { didSet { needsLayout = true } }
    var ringHole: NSRect = .zero { didSet { needsLayout = true } }
    private let ring = CAShapeLayer()
    /// Chrome's two shadows around the whole frame, masked to its outside so none falls on the bar in the cut-out.
    private let shadows = [CALayer(), CALayer()]
    private let shadowMask = CAShapeLayer()
    private let shadowHost = CALayer()
    /// Above the bar: the card alone, rounded on every corner.
    var opensUpward = false { didSet { needsLayout = true } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        // The transparent host is layout-only. The card is the AX list so
        // VoiceOver can enter the suggestion popup and move through rows.
        setAccessibilityElement(false)
        card.setAccessibilityElement(true)
        card.setAccessibilityRole(.list)
        wantsLayer = true
        layer?.masksToBounds = false
        card.wantsLayer = true
        // Circular, as the ring's arcs, the shadow's outline and Chrome's own corners.
        card.layer?.cornerCurve = .circular
        card.layer?.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        card.layer?.masksToBounds = false
        // The frame's shadow, under the card and the ring: one outline around both (the bar's card top casts none).
        shadows.forEach { shadowHost.addSublayer($0) }
        shadowMask.fillRule = .evenOdd
        shadowHost.mask = shadowMask
        layer?.addSublayer(shadowHost)
        card.layer?.masksToBounds = true
        addSubview(card)
        ring.fillRule = .evenOdd
        layer?.addSublayer(ring)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layout() {
        super.layout()
        card.frame = cardFrame
        let radius = OmnibarStyle.cardCornerRadius
        // Downward: the card's bottom corners, the ring's top ones make the frame's four. Upward: the card's four.
        card.layer?.maskedCorners = ringFrame.isEmpty
            ? [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner]
            : [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        card.layer?.cornerRadius = radius
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ring.frame = bounds
        ring.path = ringFrame.isEmpty ? nil : Self.ringPath(ringFrame, hole: ringHole, radius: radius)
        layoutShadow(outline: cardFrame.union(ringFrame), radius: radius)
        CATransaction.commit()
        refresh()
    }

    /// Chrome's `--omnibox-webui-shadow` around `outline`: drawn only outside it (the mask), so the bar in the cut-out
    /// stays clean.
    private func layoutShadow(outline: NSRect, radius: CGFloat) {
        let path = CGPath(roundedRect: outline, cornerWidth: radius, cornerHeight: radius, transform: nil)
        let spread = OmnibarStyle.popup(OmnibarStyle.ChromePopup.ambientShadow.offset + OmnibarStyle.ChromePopup.ambientShadow.blur * 2)
        shadowHost.frame = bounds
        let mask = CGMutablePath()
        mask.addRect(bounds.insetBy(dx: -spread, dy: -spread))
        mask.addPath(path)
        // Above the bar, the card's bottom edge sits on the bar: the bar (its frame's width, under the card) takes no
        // shadow; the shadow beside the bar stays.
        if opensUpward { mask.addRect(NSRect(x: outline.minX, y: outline.minY - spread, width: outline.width, height: spread)) }
        shadowMask.frame = bounds
        shadowMask.path = mask
        for (layer, spec) in zip(shadows, [OmnibarStyle.ChromePopup.keyShadow, OmnibarStyle.ChromePopup.ambientShadow]) {
            layer.frame = bounds
            layer.shadowPath = path
            layer.shadowOpacity = Float(spec.alpha)
            layer.shadowRadius = OmnibarStyle.popup(spec.blur) / 2
            // The view's y grows up: Chrome's shadow falls down.
            layer.shadowOffset = CGSize(width: 0, height: -OmnibarStyle.popup(spec.offset))
        }
    }

    /// `rect` with its top corners rounded by `radius` (the view's y grows up), and `hole` as a second subpath, for an
    /// even-odd fill.
    static func ringPath(_ rect: NSRect, hole: NSRect, radius: CGFloat) -> CGPath {
        let r = min(radius, rect.width / 2, rect.height)
        let path = CGMutablePath()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.maxY), tangent2End: CGPoint(x: rect.maxX - r, y: rect.maxY), radius: r)
        path.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.maxY), tangent2End: CGPoint(x: rect.minX, y: rect.maxY - r), radius: r)
        path.closeSubpath()
        if !hole.isEmpty { path.addRect(hole) }
        return path
    }

    /// The card never scrolls (at most 15 rows); the wheel must not reach
    /// the page under it either.
    override func scrollWheel(with event: NSEvent) {}

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refresh()
    }

    func setAccessibilityRows(_ rows: [SuggestionRowView]) {
        card.setAccessibilityRows(rows)
        card.setAccessibilityChildren(rows)
        rows.forEach { $0.setAccessibilityParent(card) }
    }

    private func refresh() {
        performWithTheme {
            card.layer?.backgroundColor = OmnibarStyle.cardFill.cgColor
            ring.fillColor = OmnibarStyle.cardFill.cgColor
            let shadow = OmnibarStyle.popupShadowColor.cgColor
            shadows.forEach { $0.shadowColor = shadow }
        }
    }
}
