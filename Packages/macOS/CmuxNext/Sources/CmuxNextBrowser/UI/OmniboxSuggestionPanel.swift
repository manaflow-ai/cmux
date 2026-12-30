import AppKit
import CmuxNextDesign
import QuartzCore

/// The lower part of the suggestion card: flush under the bar, as wide as
/// the bar (`OmnibarCardTopView`), rounded at the bottom only (flush above
/// a bar at the bottom of its pane and rounded at the top, `upward`), with
/// 28 pt rows whose icon and text line up with the bar's chip and text.
/// It draws on the window's overlay host in the `.pane` layer, clipped to
/// the browser pane (plans/cmux-next/overlay-host.md), so it stays above
/// Chromium page windows without a panel of its own and never takes key
/// status from the field being edited.
///
/// Rows only report the pointer and clicks; the omnibar state machine
/// decides which one row is highlighted.
final class OmniboxSuggestionPanel {
    var onPick: ((Int, OmnibarInput.Disposition) -> Void)?
    /// Pointer over row (nil: left the rows), in screen points.
    var onHover: ((Int?, CGPoint) -> Void)?

    private lazy var content = SuggestionCardView()
    private var rows: [SuggestionRowView] = []
    /// Preview favicon for the bar's leading chip (``PageInfoChipButton``): the highlighted row's loaded site icon, or nil.
    var onPreviewFavicon: ((NSImage?) -> Void)?
    private(set) var overlay: OverlayHandle? {
        didSet { if overlay == nil { onPreviewFavicon?(nil) } }
    }
    /// The bar's window rect the card was last placed at, and on which side,
    /// so a later layout can tell whether the card must move (`follow`).
    private var placedAnchor: NSRect?
    private var placedUpward = false
    /// The card top's reach it was placed with (`OmnibarStyle.cardTopOutset`): the bar's tab strip can come or go in place.
    private var placedReach: CGFloat = 0

    var isVisible: Bool { overlay.map { !$0.isDismissed } ?? false }

    /// The card view (tests draw it).
    var cardView: NSView { content.card }

    /// Whether the card fades in when it is presented (`show`).
    private var fadesIn = true
    /// Row views made so far (tests: typing reuses them).
    private(set) var rowViewsMade = 0

    /// Site icons for page rows (`AddressBarView.rowFavicon`).
    var faviconSource: ((_ url: URL, _ fetching: Bool, _ onUpdate: @escaping @MainActor (NSImage) -> Void) async -> NSImage?)? {
        didSet { rows.forEach { $0.faviconSource = faviconSource } }
    }

    /// Shows `suggestions` under `anchor` (the bar), or above it when `upward`, clipped to `pane`.
    /// Rows already on the card take the new matches in place, so typing
    /// never rebuilds the card (no flash, hover tracking kept); only a
    /// longer list adds rows and a shorter one removes the extra ones.
    /// `fades`: false for the recent pages that stand in for rows an edit just took off (`OmnibarState.Popup.replacesTypedRows`).
    func show(_ suggestions: [BrowserSuggestion], highlighted: Int?, at anchor: NSView, upward: Bool = false, pane: NSView, in window: NSWindow, fades: Bool = true) {
        fadesIn = fades
        let count = rows.count
        if count > suggestions.count {
            rows[suggestions.count...].forEach { $0.removeFromSuperview() }
            rows.removeLast(count - suggestions.count)
        }
        let details = SuggestionRowView.shownDetails(suggestions)
        for (index, suggestion) in suggestions.enumerated() {
            if index < rows.count {
                rows[index].show(suggestion, detail: details[index])
            } else {
                let row = SuggestionRowView(suggestion: suggestion, detail: details[index], faviconSource: faviconSource)
                rowViewsMade += 1
                row.onFaviconLoaded = { [weak self] in self?.updatePreview() }
                row.onClick = { [weak self] disposition in self?.onPick?(index, disposition) }
                row.onPointer = { [weak self] inside, pointer in
                    guard let self else { return }
                    // Leaving one row for the next keeps the pointer on the card: the next row's entry takes the
                    // highlight. Clearing it in between flashed the keyboard's row (Lucas 2026-11-14). Only leaving the
                    // card clears the hover.
                    if !inside, self.cardContains(screenPoint: pointer) { return }
                    self.onHover?(inside ? index : nil, pointer)
                }
                rows.append(row)
                content.card.addSubview(row)
            }
            rows[index].isHighlighted = index == highlighted
        }
        if rows.count != count { content.setAccessibilityRows(rows) }
        overlay?.startTakingMouse() // a kept card (`keep`) is the bar's own again
        place(at: anchor, upward: upward, pane: pane, in: window)
        updatePreview()
    }

    /// Reads the current highlight even when a previous row's icon finishes loading.
    private func updatePreview() {
        let row = isVisible ? rows.first(where: { $0.isHighlighted }) : nil
        onPreviewFavicon?(row?.showsFavicon == true ? row?.icon.image : nil)
    }

    /// Leaves the card where it is for a bar that keeps it over its tab's close (`OmnibarKeptCard`): its rows are the
    /// closed tab's, so none is highlighted and none takes a click until the bar's next rows show (`show`).
    func keep() {
        highlight(nil)
        overlay?.stopTakingMouse()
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
        let rowStep = OmnibarStyle.rowHeight + OmnibarStyle.rowGap
        let cardHeight = CGFloat(rows.count) * rowStep + OmnibarStyle.cardBottomPadding
        let cardWidth = anchorRect.width + 2 * outset
        // Helium's card reaches above and beside the bar (`cardTopOutset`, `cardSideOutset`) up to the tabs, so the
        // panel draws that ring too, around a cut-out where the bar paints the same fill (Lucas 2026-11-14: "we need
        // the search to touch the tab"). Drawn in the bar's own toolbar, the strip above covered it.
        let topReach = OmnibarStyle.cardTopOutset(bar: anchor)
        placedReach = topReach
        let ring = !upward && (topReach > 0 || outset > 0)
        let ringHeight = ring ? anchorRect.height + topReach : 0
        let contentSize = NSSize(width: cardWidth, height: cardHeight + ringHeight)
        if content.frame.size != contentSize { content.setFrameSize(contentSize) }
        content.cardFrame = NSRect(x: 0, y: 0, width: cardWidth, height: cardHeight)
        content.ringFrame = ring ? NSRect(x: 0, y: cardHeight, width: cardWidth, height: ringHeight) : .zero
        content.ringHole = ring ? NSRect(x: outset, y: cardHeight, width: anchorRect.width, height: anchorRect.height) : .zero
        content.opensUpward = upward
        // Rows from the top, inset (4 at the sides, 2 above each).
        let rowWidth = cardWidth - 2 * OmnibarStyle.rowSideInset
        let iconCenter = outset + OmnibarStyle.chipLeading + OmnibarStyle.chipSize / 2 - OmnibarStyle.rowSideInset
        let textLead = outset + OmnibarStyle.chipLeading + OmnibarStyle.chipSize + OmnibarStyle.textLeading - OmnibarStyle.rowSideInset - OmnibarStyle.rowLabelTextInset
        for (index, row) in rows.enumerated() {
            let top = cardHeight - OmnibarStyle.rowGap - CGFloat(index) * rowStep
            let nextFrame = NSRect(x: OmnibarStyle.rowSideInset, y: top - OmnibarStyle.rowHeight, width: rowWidth, height: OmnibarStyle.rowHeight)
            if row.frame != nextFrame { row.frame = nextFrame }
            // Icon and text line up with the bar's chip and text.
            if row.leadingIconCenter != iconCenter { row.leadingIconCenter = iconCenter }
            if row.textLeading != textLead { row.textLeading = textLead }
        }
        content.needsLayout = true
        // The card takes the omnibar's theme scope (its room or workspace).
        anchor.themeScope.fullStrength.root(content)

        let origin = NSRect(x: anchorRect.minX - outset, y: upward ? anchorRect.maxY : anchorRect.minY - cardHeight,
                            width: cardWidth, height: cardHeight + ringHeight)
        var clip = pane.convert(pane.bounds, to: nil)
        // The ring reaches over the tab strip's bottom edge, outside the pane.
        if ring { clip.size.height = max(clip.height, origin.maxY - clip.minY) }
        // Only the rows take the pointer: the ring and its cut-out leave clicks to the bar and the tabs.
        let mouseRect = content.cardFrame
        // Open over this window (in-window or in the overlay panel): moved in place, never faded in again per key.
        if let overlay, overlay.isShown(over: window) {
            overlay.update(paneClip: clip)
            overlay.update(anchor: origin, modalRegion: nil, mouseRect: mouseRect)
            return
        }
        overlay?.dismiss()
        var options = OverlayOptions(kind: .attached, anchor: origin, layer: .pane(clip: clip))
        options.mouseRect = mouseRect
        options.keepsContentAlpha = true
        if OmnibarStyle.drawsUnifiedCardBorder || !fadesIn {
            content.alphaValue = 1
            let handle = WindowOverlayHost.host(for: window).present(content, options: options)
            handle.onDismiss = { [weak self, weak handle] in
                if self?.overlay === handle { self?.overlay = nil }
            }
            overlay = handle
            return
        }
        // Helium fades its popup in over 82 ms (`MotionFade.omniboxPopup`).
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
            updatePreview()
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
    var cardFrame: NSRect = .zero { didSet { if cardFrame != oldValue { needsLayout = true } } }
    /// The part of the card above the rows, around the bar (zero when the card opens upward or has no outset): its top
    /// corners rounded as the card's, `ringHole` (the bar) cut out.
    var ringFrame: NSRect = .zero { didSet { if ringFrame != oldValue { needsLayout = true } } }
    var ringHole: NSRect = .zero { didSet { if ringHole != oldValue { needsLayout = true } } }
    let ring = CALayer()
    /// The ring's mask: all of it but the bar.
    let ringCut = CAShapeLayer()
    private let shadowClip = CALayer()
    private let shadowCaster = CALayer()
    private var casterShadowCache = ShadowPathCache()
    private let borderLayer = CAShapeLayer()
    private static let shadowClipActions: [String: any CAAction] = ["frame": NSNull(), "bounds": NSNull(), "position": NSNull(), "hidden": NSNull()]
    private static let shadowCasterActions: [String: any CAAction] = ["frame": NSNull(), "bounds": NSNull(), "position": NSNull(), "shadowPath": NSNull(), "shadowColor": NSNull()]
    private static let borderActions: [String: any CAAction] = ["path": NSNull(), "frame": NSNull(), "bounds": NSNull(), "position": NSNull(), "strokeColor": NSNull(), "lineWidth": NSNull()]
    private static let ringActions: [String: any CAAction] = ["frame": NSNull(), "bounds": NSNull(), "position": NSNull(), "hidden": NSNull(), "cornerRadius": NSNull(), "backgroundColor": NSNull(), "path": NSNull()]
    private struct RingCutKey: Equatable { let bounds: CGRect, hole: CGRect }
    private struct BorderPathKey: Equatable { let bounds: CGRect, radius: CGFloat, lineWidth: CGFloat, opensUpward: Bool }
    struct LayoutKey: Equatable { let bounds: NSRect, cardFrame: NSRect, ringFrame: NSRect, ringHole: NSRect, opensUpward: Bool, unified: Bool, radius: CGFloat, lineWidth: CGFloat }
    struct PaintKey: Equatable { let cardFill: CGColor, shadow: CGColor, cardBorder: CGColor }
    private var ringCutKey: RingCutKey?
    private var borderPathKey: BorderPathKey?
    private(set) var appliedLayoutKey: LayoutKey?
    private(set) var appliedPaintKey: PaintKey?
    /// Above the bar: rounded at the top, not the bottom.
    var opensUpward = false { didSet { if opensUpward != oldValue { needsLayout = true } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        // The transparent host is layout-only. The card is the AX list so
        // VoiceOver can enter the suggestion popup and move through rows.
        setAccessibilityElement(false)
        card.setAccessibilityElement(true)
        card.setAccessibilityRole(.list)
        wantsLayer = true
        layer?.masksToBounds = false
        shadowClip.masksToBounds = true
        shadowClip.actions = Self.shadowClipActions
        let elevation = PopupStyle.elevation2
        shadowCaster.shadowOpacity = Float(elevation.alpha)
        shadowCaster.shadowRadius = elevation.layerRadius
        shadowCaster.shadowOffset = elevation.layerOffset()
        shadowCaster.actions = Self.shadowCasterActions
        shadowClip.addSublayer(shadowCaster)
        layer?.addSublayer(shadowClip)
        card.wantsLayer = true
        card.layer?.cornerCurve = .continuous
        card.layer?.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        card.layer?.masksToBounds = false
        borderLayer.fillColor = nil
        borderLayer.lineCap = .butt
        borderLayer.lineJoin = .round
        borderLayer.zPosition = 10
        borderLayer.actions = Self.borderActions
        card.layer?.addSublayer(borderLayer)
        addSubview(card)
        ring.cornerCurve = .continuous; ring.actions = Self.ringActions
        ringCut.fillRule = .evenOdd; ringCut.actions = Self.ringActions
        ring.mask = ringCut
        layer?.addSublayer(ring)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layout() {
        super.layout()
        let unified = OmnibarStyle.drawsUnifiedCardBorder, radius = OmnibarStyle.cardCornerRadius, lineWidth = Metrics.lineWidth(1)
        let key = LayoutKey(bounds: bounds, cardFrame: cardFrame, ringFrame: ringFrame, ringHole: ringHole,
                            opensUpward: opensUpward, unified: unified, radius: radius, lineWidth: lineWidth)
        if appliedLayoutKey == key { refresh(); return }
        appliedLayoutKey = key
        if card.frame != cardFrame { card.frame = cardFrame }
        let curve: CALayerCornerCurve = unified ? .circular : .continuous
        if card.layer?.cornerCurve != curve { card.layer?.cornerCurve = curve }
        let corners: CACornerMask = opensUpward ? [.layerMinXMaxYCorner, .layerMaxXMaxYCorner] : [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        if card.layer?.maskedCorners != corners { card.layer?.maskedCorners = corners }
        // The bar's corner (it follows the look live).
        if card.layer?.cornerRadius != radius { card.layer?.cornerRadius = radius }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if ring.isHidden != ringFrame.isEmpty { ring.isHidden = ringFrame.isEmpty }
        if ring.frame != ringFrame { ring.frame = ringFrame }
        if ring.cornerRadius != radius { ring.cornerRadius = radius }
        let ringCorners: CACornerMask = [.layerMinXMaxYCorner, .layerMaxXMaxYCorner]
        if ring.maskedCorners != ringCorners { ring.maskedCorners = ringCorners }
        if ringCut.frame != ring.bounds { ringCut.frame = ring.bounds }
        let offsetHole = ringHole.offsetBy(dx: -ringFrame.minX, dy: -ringFrame.minY)
        let nextRingKey = RingCutKey(bounds: ring.bounds, hole: offsetHole)
        if ringCutKey != nextRingKey {
            ringCutKey = nextRingKey
            ringCut.path = Self.ringCutPath(ring.bounds, hole: offsetHole)
        }
        if unified, !cardFrame.isEmpty {
            let bleed: CGFloat = 48
            if shadowClip.isHidden { shadowClip.isHidden = false }
            let clipFrame = opensUpward
                ? CGRect(x: cardFrame.minX - bleed, y: cardFrame.minY, width: cardFrame.width + 2 * bleed, height: cardFrame.height + bleed)
                : CGRect(x: cardFrame.minX - bleed, y: cardFrame.minY - bleed, width: cardFrame.width + 2 * bleed, height: cardFrame.height + bleed)
            if shadowClip.frame != clipFrame { shadowClip.frame = clipFrame }
            let casterFrame = opensUpward
                ? CGRect(x: bleed, y: -40, width: cardFrame.width, height: cardFrame.height + 40)
                : CGRect(x: bleed, y: bleed, width: cardFrame.width, height: cardFrame.height + 40)
            if shadowCaster.frame != casterFrame { shadowCaster.frame = casterFrame }
            casterShadowCache.update(layer: shadowCaster, active: true, rect: shadowCaster.bounds, cornerRadius: radius)
            if borderLayer.frame != card.bounds { borderLayer.frame = card.bounds }
            if borderLayer.lineWidth != lineWidth { borderLayer.lineWidth = lineWidth }
            let nextBorderKey = BorderPathKey(bounds: card.bounds, radius: radius, lineWidth: lineWidth, opensUpward: opensUpward)
            if borderPathKey != nextBorderKey {
                borderPathKey = nextBorderKey
                borderLayer.path = OmnibarStyle.openSeamBorderPath(in: card.bounds, radius: radius, lineWidth: lineWidth, openBottom: opensUpward)
            }
        } else {
            if !shadowClip.isHidden { shadowClip.isHidden = true }
            casterShadowCache.update(layer: shadowCaster, active: false, cornerRadius: 0)
            if borderPathKey != nil || borderLayer.path != nil {
                borderPathKey = nil
                borderLayer.path = nil
            }
        }
        CATransaction.commit()
        refresh()
    }

    /// What of the ring shows, in its own coordinates: all of `bounds` but `hole`, for an even-odd fill.
    static func ringCutPath(_ bounds: CGRect, hole: CGRect) -> CGPath {
        let path = CGMutablePath()
        path.addRect(bounds)
        let cut = hole.intersection(bounds)
        if !cut.isEmpty { path.addRect(cut) }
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
            let fillCG = OmnibarStyle.cardFill.cgColor, shadowCG = Palette.shadow.cgColor, borderCG = OmnibarStyle.cardBorder.cgColor
            let key = PaintKey(cardFill: fillCG, shadow: shadowCG, cardBorder: borderCG)
            if appliedPaintKey == key, card.layer?.backgroundColor == fillCG, ring.backgroundColor == fillCG,
               shadowCaster.shadowColor == shadowCG, borderLayer.strokeColor == borderCG { return }
            appliedPaintKey = key
            if card.layer?.backgroundColor != fillCG { card.layer?.backgroundColor = fillCG }
            if ring.backgroundColor != fillCG { ring.backgroundColor = fillCG }
            if shadowCaster.shadowColor != shadowCG { shadowCaster.shadowColor = shadowCG }
            if borderLayer.strokeColor != borderCG { borderLayer.strokeColor = borderCG }
        }
    }
}
