import AppKit
import CmuxNextDesign
import CmuxNextDesignTokens
import CmuxNextCompat

/// The card's own view: the title on one line and the change line wrapped in full, drawn with TextKit so each
/// line's capitals and baseline sit exactly where the page's trimmed boxes put them. Flipped.
@MainActor
final class UpdatedCardView: NSView {
    /// The last layout: the slot asks on every sidebar layout (each frame of a divider drag), and a width,
    /// words or type size it has seen is not laid out again.
    private var measured: (key: UpdatedCardRenderCache.MeasureKey, layout: Layout)?
    /// Ends the " · Copied" note on the title (the page's 1.5 s).
    private let copiedUntil = DemandTimer(owner: "sidebar.updated-card.copied")
    private var copied = false
    var onResize: (() -> Void)?
    var onDrag: ((SidebarCardDrag) -> Void)?
    var place = SidebarCardPlace(anchor: .bottom, above: 0, below: 0)
    private var press: (start: NSPoint, dragging: Bool)?
    let rimTop = CALayer(), rimBottom = CALayer()
    let renderCache = UpdatedCardRenderCache()

    var text: UpdatedCardText? {
        didSet { if text != oldValue { changed() } }
    }
    /// The span's notes are loading: the change line is three still dots (the page's NoteLoading).
    var loading = false {
        didSet { if loading != oldValue { changed() } }
    }

    private static var metrics: SidebarCardMetrics { SidebarRowTokens.current.card }
    /// Points per CSS px of the page this card stands in for (`app.uiScale`).
    static var scale: CGFloat { max(DesignSettings.shared.uiScale, 0.01) }
    /// The words' inset on every side (`--wn-side`, the grid base times 3).
    static var side: CGFloat { LayoutGrid.base * 3 * scale }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false
        layer?.cornerCurve = .continuous
        renderCache.attachRimMasks(top: rimTop, bottom: rimBottom, to: layer)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    nonisolated override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var wantsUpdateLayer: Bool { false }

    // A new width wraps the words anew in this pass.
    override func setFrameSize(_ newSize: NSSize) {
        let rewraps = newSize.width != frame.width
        super.setFrameSize(newSize)
        if rewraps { needsLayout = true; needsDisplay = true }
    }

    private func changed() {
        measured = nil
        renderCache.invalidateDraw()
        setAccessibilityLabel(text.map { "\($0.headline). \(($0.area.map { "\($0) " } ?? "") + $0.line)" })
        setAccessibilityHelp(text?.copyVersion)
        needsLayout = true
        needsDisplay = true
        onResize?()
    }

    // MARK: Type

    struct Fonts {
        var title: NSFont
        var note: NSFont
        var area: NSFont
        /// `line-height: 1.3` of each size, rounded as WebKit rounds a line box.
        var titleLine: CGFloat { (title.pointSize * 1.3).rounded() }
        var noteLine: CGFloat { (note.pointSize * 1.3).rounded() }
    }

    static var fonts: Fonts {
        let m = metrics
        return Fonts(title: .systemFont(ofSize: m.titleSize, weight: .semibold), note: .systemFont(ofSize: m.noteSize),
                     area: .systemFont(ofSize: m.noteSize, weight: .semibold))
    }

    /// The change line's ink: the page's `--page-text-2`, raised on the card to the text at 88% so it holds
    /// 4.5:1 over a bright photograph behind the glass.
    private static var noteInk: NSColor { Palette.textPrimary.withAlphaComponent(0.88) }

    private func titleString(_ text: UpdatedCardText) -> NSAttributedString {
        let fonts = Self.fonts
        let words = copied ? "\(text.headline) · \(text.copied)" : text.headline
        return NSAttributedString(string: words, attributes: [.font: fonts.title, .foregroundColor: Palette.textPrimary,
                                                               .paragraphStyle: cachedStyle(fonts.titleLine, wraps: false)])
    }

    private func noteString(_ text: UpdatedCardText) -> NSAttributedString {
        let fonts = Self.fonts
        let style = cachedStyle(fonts.noteLine, wraps: true)
        let out = NSMutableAttributedString()
        if let area = text.area {
            out.append(NSAttributedString(string: area + " ", attributes: [.font: fonts.area, .foregroundColor: Palette.textPrimary, .paragraphStyle: style]))
        }
        out.append(NSAttributedString(string: text.line, attributes: [.font: fonts.note, .foregroundColor: Self.noteInk, .paragraphStyle: style]))
        return out
    }

    private struct StyleKey: Hashable {
        let line: CGFloat
        let wraps: Bool
    }

    private struct BaselineKey: Hashable {
        let font: NSFont
        let line: CGFloat
    }

    private static let maxCachedMetrics = 32
    private var cachedStyles: [StyleKey: NSParagraphStyle] = [:], styleOrder: [StyleKey] = [], styleOrderHead = 0
    private var cachedBaselines: [BaselineKey: CGFloat] = [:], baselineOrder: [BaselineKey] = [], baselineOrderHead = 0

    func cachedStyle(_ line: CGFloat, wraps: Bool) -> NSParagraphStyle {
        let key = StyleKey(line: line, wraps: wraps)
        if let cached = cachedStyles[key] { return cached }
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = line
        style.maximumLineHeight = line
        // `overflow-wrap: anywhere`: a word longer than the line breaks inside it rather than overflowing.
        style.lineBreakMode = wraps ? .byWordWrapping : .byClipping
        let immutable = (style.copy() as? NSParagraphStyle) ?? style
        while cachedStyles.count >= Self.maxCachedMetrics, styleOrderHead < styleOrder.count {
            cachedStyles.removeValue(forKey: styleOrder[styleOrderHead]); styleOrderHead += 1
        }
        if styleOrderHead >= Self.maxCachedMetrics { styleOrder.removeFirst(styleOrderHead); styleOrderHead = 0 }
        cachedStyles[key] = immutable; styleOrder.append(key)
        return immutable
    }

    // MARK: Layout

    /// Where each line's words sit, in the card's flipped points.
    struct Layout: Equatable {
        /// The title's first baseline and the note's baselines, from the card's top.
        var titleBaseline: CGFloat = 0
        var noteBaselines: [CGFloat] = []
        /// The note's text box: its line fragments' origin and width.
        var noteOrigin = CGPoint.zero
        var titleOrigin = CGPoint.zero
        var titleWidth: CGFloat = 0
        var noteWidth: CGFloat = 0
        var height: CGFloat = 0
    }

    /// The card's height `width` wide.
    func fittingHeight(width: CGFloat) -> CGFloat { layout(width: width).height }

    /// The title's capitals' middle from the card's top: the host centers its x there (the page's
    /// `titleLineMid`, the middle of the title's trimmed cap box).
    var titleLineMid: CGFloat {
        text == nil ? 0 : Self.side + Self.fonts.title.capHeight / 2
    }

    /// The room the host's x takes at the title line's end (`padding-right: calc(--wn-close + --wn-gap)`).
    private static var closeRoom: CGFloat { metrics.closeSide + metrics.gap }

    func layout(width: CGFloat) -> Layout {
        guard let text else { return Layout() }
        let m = Self.metrics, fonts = Self.fonts
        let key = UpdatedCardRenderCache.MeasureKey(width: width, headline: text.headline, copied: copied, area: text.area, line: text.line,
                             loading: loading, uiScale: Self.scale, titleSize: m.titleSize, noteSize: m.noteSize,
                             closeSide: m.closeSide, gap: m.gap)
        if let measured, measured.key == key { return measured.layout }
        var l = Layout()
        let side = Self.side, inner = max(0, width - 2 * side)
        l.titleWidth = max(0, inner - Self.closeRoom)
        l.noteWidth = inner
        // The title's capitals stand `side` in from the top.
        l.titleBaseline = side + fonts.title.capHeight
        // The note's baselines in its own box (from its first line's top), wrapped `inner` wide.
        let lines = loading ? [fonts.noteLine - Self.descent(fonts)] : Self.baselines(noteString(text), width: inner)
        let noteCapToLast = (lines.last ?? 0) - ((lines.first ?? 0) - fonts.note.capHeight)
        // At least half the title's size between the title's baseline and the note's capitals; the composer's
        // box as the least height, the note's last baseline `side` up from the bottom (`space-between`).
        let natural = side + fonts.title.capHeight + max(m.titleSize * 0.5, m.gap) + noteCapToLast + side
        l.height = ceil(max(LayoutGrid.composerBox * Self.scale, natural))
        let lastBaseline = l.height - side
        let shift = lastBaseline - (lines.last ?? 0)
        l.noteBaselines = lines.map { $0 + shift }
        l.noteOrigin = CGPoint(x: side, y: shift)
        // The title's line box top: its baseline less the line box's ascent above the baseline.
        l.titleOrigin = CGPoint(x: side, y: l.titleBaseline - cachedBaselineInLine(fonts.title, line: fonts.titleLine))
        measured = (key, l)
        return l
    }

    /// The baseline's distance from the top of a line box `line` tall in `font`, as TextKit sets it.
    func cachedBaselineInLine(_ font: NSFont, line: CGFloat) -> CGFloat {
        let key = BaselineKey(font: font, line: line)
        if let cached = cachedBaselines[key] { return cached }
        let s = NSAttributedString(string: "X", attributes: [.font: font, .paragraphStyle: cachedStyle(line, wraps: false)])
        let result = Self.baselines(s, width: 10_000).first ?? font.ascender
        while cachedBaselines.count >= Self.maxCachedMetrics, baselineOrderHead < baselineOrder.count {
            cachedBaselines.removeValue(forKey: baselineOrder[baselineOrderHead]); baselineOrderHead += 1
        }
        if baselineOrderHead >= Self.maxCachedMetrics { baselineOrder.removeFirst(baselineOrderHead); baselineOrderHead = 0 }
        cachedBaselines[key] = result; baselineOrder.append(key)
        return result
    }

    private static func descent(_ fonts: Fonts) -> CGFloat { -fonts.note.descender }

    /// Each line's baseline from the top of `string` laid out `width` wide (TextKit's own line breaking).
    private static func baselines(_ string: NSAttributedString, width: CGFloat) -> [CGFloat] {
        let (storage, manager, container) = textKit(string, width: width)
        return withExtendedLifetime(storage) {
            manager.ensureLayout(for: container)
            var out: [CGFloat] = []
            var glyph = 0
            let count = manager.numberOfGlyphs
            while glyph < count {
                var range = NSRange()
                let fragment = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: &range)
                out.append(fragment.minY + manager.location(forGlyphAt: glyph).y)
                glyph = NSMaxRange(range)
            }
            return out
        }
    }

    /// The storage comes back too: a layout manager does not keep its storage, so a caller holds it (with
    /// `withExtendedLifetime`) for as long as it asks the manager anything; freed, the manager has no glyphs.
    private static func textKit(_ string: NSAttributedString, width: CGFloat) -> (NSTextStorage, NSLayoutManager, NSTextContainer) {
        let storage = NSTextStorage(attributedString: string)
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: max(width, 1), height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        return (storage, manager, container)
    }

    override func layout() {
        super.layout()
        _ = layout(width: bounds.width)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let material = UpdatedCardMaterial(appearance: effectiveAppearance)
        let radius = LayoutGrid.composerRadius * Self.scale
        let hair = 1 / max(window?.backingScaleFactor ?? WindowlessScale.current ?? 2, 1)
        // The fill is the view's own layer: a sublayer would cover the words ``draw(_:)`` paints into it.
        layer?.cornerRadius = radius
        layer?.backgroundColor = material.fill.cgColor
        layer?.borderWidth = material.edge == nil ? 0 : hair
        layer?.borderColor = material.edge?.cgColor
        // The top-lit rim inside the edge: one hairline of light at the top, a fainter one at the bottom.
        let rimFrame = bounds.insetBy(dx: hair, dy: hair)
        let rimRadius = max(0, radius - hair)
        let rimBounds = NSRect(origin: .zero, size: rimFrame.size)
        renderCache.updateRimMasksIfNeeded(bounds: rimBounds, radius: rimRadius, hair: hair,
                                           visible: material.rimTop != nil || material.rimBottom != nil)
        for (rim, color) in [(rimTop, material.rimTop), (rimBottom, material.rimBottom)] {
            rim.isHidden = color == nil
            if rim.frame != rimFrame { rim.frame = rimFrame }
            if rim.cornerRadius != rimRadius { rim.cornerRadius = rimRadius }
            rim.backgroundColor = color?.cgColor
        }
        CATransaction.commit()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        renderCache.invalidateRimMasks()
        needsLayout = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        measured = nil
        renderCache.invalidateDraw()
        needsLayout = true
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let text else { return }
        let l = layout(width: bounds.width), fonts = Self.fonts
        let cacheKey = UpdatedCardRenderCache.DrawKey(
            text: text, copied: copied, loading: loading,
            titleSize: fonts.title.pointSize, noteSize: fonts.note.pointSize, noteWidth: l.noteWidth
        )
        let (title, usesReusableNote) = renderCache.resolveTitleAndNote(
            key: cacheKey, loading: loading, noteWidth: l.noteWidth,
            makeTitle: { titleString(text) }, makeNote: { noteString(text) }
        )
        // The title: one line, clipped short of the x.
        NSGraphicsContext.saveGraphicsState()
        NSRect(x: l.titleOrigin.x, y: 0, width: l.titleWidth, height: bounds.height).clip()
        title.draw(with: NSRect(x: l.titleOrigin.x, y: l.titleOrigin.y, width: 10_000, height: fonts.titleLine),
                   options: [.usesLineFragmentOrigin])
        NSGraphicsContext.restoreGraphicsState()
        if loading {
            // Three still dots on the note's baseline, 0.24 em wide, 0.2 em apart, in the note's ink at 55%.
            guard let ctx = NSGraphicsContext.current?.cgContext else { return }
            let d = fonts.note.pointSize * 0.24, gap = fonts.note.pointSize * 0.2
            ctx.setFillColor(Self.noteInk.withAlphaComponent(0.88 * 0.55).cgColor)
            let baseline = l.noteBaselines.last ?? 0
            for i in 0..<3 {
                ctx.fillEllipse(in: NSRect(x: l.noteOrigin.x + CGFloat(i) * (d + gap), y: baseline - d, width: d, height: d))
            }
            return
        }
        if usesReusableNote {
            renderCache.noteManager.drawGlyphs(
                forGlyphRange: renderCache.noteManager.glyphRange(for: renderCache.noteContainer),
                at: l.noteOrigin
            )
        } else {
            let (storage, manager, container) = Self.textKit(noteString(text), width: l.noteWidth)
            withExtendedLifetime(storage) { manager.drawGlyphs(forGlyphRange: manager.glyphRange(for: container), at: l.noteOrigin) }
        }
    }

    // MARK: Click to copy, drag to move

    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    override func mouseDown(with event: NSEvent) {
        press = (event.locationInWindow, false)
    }

    override func mouseDragged(with event: NSEvent) {
        guard var press else { return }
        let offset = Self.offset(from: press.start, to: event.locationInWindow)
        if !press.dragging, hypot(offset.x, offset.y) < Self.dragSlop { return }
        press.dragging = true
        self.press = press
        onDrag?(SidebarCardDrag(offset: offset))
    }

    override func mouseUp(with event: NSEvent) {
        guard let press else { return }
        self.press = nil
        let offset = Self.offset(from: press.start, to: event.locationInWindow)
        if press.dragging { return onDrag?(SidebarCardDrag(offset: offset, drop: Self.drop(offset: offset, place: place))) ?? () }
        // A click on the build's name ("Nightly") copies the version, as the page's name button did.
        if nameRect().contains(convert(event.locationInWindow, from: nil)) { copyVersion() }
    }

    /// The build's name in the title, in the card's points.
    func nameRect() -> NSRect {
        guard let text, let range = text.headline.range(of: text.name) else { return .zero }
        let l = layout(width: bounds.width)
        let title = titleString(text)
        let (storage, manager, container) = Self.textKit(title, width: 10_000)
        let rect = withExtendedLifetime(storage) {
            manager.boundingRect(forGlyphRange: manager.glyphRange(forCharacterRange: NSRange(range, in: text.headline), actualCharacterRange: nil), in: container)
        }
        return rect.offsetBy(dx: l.titleOrigin.x, dy: l.titleOrigin.y).intersection(
            NSRect(x: l.titleOrigin.x, y: 0, width: l.titleWidth, height: bounds.height))
    }

    /// How far the pointer moves before a press becomes a drag.
    static let dragSlop: CGFloat = 4

    /// The pointer's move in the host's flipped points (y grows down).
    static func offset(from start: NSPoint, to end: NSPoint) -> CGPoint { CGPoint(x: end.x - start.x, y: start.y - end.y) }

    /// Where a card let go at `offset` rests: past half the room toward the other end, there.
    static func drop(offset: CGPoint, place: SidebarCardPlace) -> SidebarCardAnchor {
        switch place.anchor {
        case .bottom: -offset.y > max(place.above, 1) / 2 ? .top : .bottom
        case .top: offset.y > max(place.below, 1) / 2 ? .bottom : .top
        }
    }

    private func copyVersion() {
        guard let text else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text.version, forType: .string)
        copied = true
        changed()
        // A new copy restarts the note's time.
        copiedUntil.schedule(after: .milliseconds(1500)) { @MainActor [weak self] in
            self?.copied = false
            self?.changed()
        }
    }
}
