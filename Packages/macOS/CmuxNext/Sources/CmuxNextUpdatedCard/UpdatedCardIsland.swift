public import AppKit
import CmuxNextCompat
import CmuxNextDesign
public import CmuxNextSidebar
public import CmuxNextUpdater
import CmuxNextWakeups

/// The "cmux Updated!" card, native (Lawrence 2026-12: no React in small things like popovers and
/// toasts). Two lines on the host's native glass (``SidebarUpdatedCardHost/glass``, the composer's material and
/// corner; this view paints none, ``paintsOwnGlass``): "Updated to Nightly" (a click copies the version) alone on
/// its line (Lawrence 2026-11-07: the title was cut to fit What's New beside it; What's New leads the
/// popover), and the top change ("Fixed: …") of every build the update spans. The host draws the x on the title line (``titleLineMid``), the frost while the card
/// stands over rows, and runs the drag this view reports (``onDrag``). Leo's look churn came from the
/// page's CSS glass beside the native glass; now both are the same view. Debug Settings
/// `sidebar.updatedCard.native` (off by default) picks it over the page's card (the App's `UpdateSurfaceIslands`).
@MainActor
public final class UpdatedCardIsland: SidebarSurfaceIsland {
    private weak var updater: UpdaterService?
    /// cmux relaunched behind another app after an automatic install: the headline says "in the background".
    private let relaunchedBehind: @MainActor () -> Bool
    private let card = UpdatedCardView()
    public var view: NSView { card }
    public var onHeightChange: (() -> Void)?
    public var onAction: (() -> Void)?
    public var onDismiss: (() -> Void)?
    public var onDrag: ((SidebarCardDrag) -> Void)? {
        get { card.onDrag }
        set { card.onDrag = newValue }
    }
    private var task: Task<Void, Never>?
    private let span = UpdateSpanNotes()
    private var highlights: UpdateHighlights?

    /// At the card's own width; the sidebar asks ``contentHeight(width:)`` at the width it is about to give.
    public var contentHeight: CGFloat { contentHeight(width: card.bounds.width) }
    /// The card's height `width` wide: its words wrap at the sidebar's width in the same layout pass that
    /// resizes it, so a dragged sidebar divider never shows them a frame late or clipped (Leo 2026-12-01: "i
    /// just wanna make sure it's responsive to when i resize the sidebar").
    public func contentHeight(width: CGFloat) -> CGFloat { card.text == nil || width <= 0 ? 0 : card.fittingHeight(width: width) }
    public var titleLineMid: CGFloat { card.titleLineMid }
    public var contentSettled: Bool { true }
    public var paintsOwnGlass: Bool { false }

    public init(updater: UpdaterService?, relaunchedBehind: @escaping @MainActor () -> Bool) {
        self.updater = updater
        self.relaunchedBehind = relaunchedBehind
        card.onResize = { [weak self] in self?.onHeightChange?() }
        // task-owner: the island's; cancelled in close().
        // main-hop-allow: the card's words follow the updater's highlights; each change sets two labels' text (a
        // handful per update), and the observation it awaits fires only when the highlights change.
        task = Task { @MainActor [weak self] in
            for await highlights in ObservationStream({ [weak self] in self?.updater?.surfaceHighlights(updated: true) }) {
                guard let self else { return }
                self.highlights = highlights
                render()
                if let highlights { span.load(highlights.changelog, from: updater?.changelogNotes) { [weak self] in self?.render() } }
            }
        }
    }

    private func render() {
        let notes = span.notes
        let behind = relaunchedBehind()
        card.text = highlights.map { UpdatedCardText($0, background: behind, span: notes) }
        onHeightChange?()
    }

    public func close() {
        task?.cancel()
        span.cancel()
    }
    public func setPlace(_ place: SidebarCardPlace) { card.place = place }
}

/// The card's own view: the headline and the change line, each wrapped in full at the card's width (Leo:
/// "show every word, grow with its lines, × on the title line", #51945; the top change in full, #53864).
/// The change line's area ("Fixed:") leads its first line in its own ink; the line's first line is indented
/// past it. Flipped.
@MainActor
final class UpdatedCardView: NSView {
    private let headline = UpdatedCardView.wrappingLabel(Typography.cardTitle)
    private let area = ThemedLabel(font: Typography.cardBody)
    private let line = UpdatedCardView.wrappingLabel(Typography.cardBody)
    /// Measures the wrapped words the way the labels lay them out.
    private let measuring = UpdatedCardView.wrappingLabel(Typography.cardBody)
    /// The last measure: the slot asks on every sidebar layout (each frame of a divider drag).
    private var measured: (key: MeasureKey, frames: Frames)?
    /// Ends the " · Copied" note on the headline.
    private let copiedUntil = DemandTimer(owner: "sidebar.updated-card.copied")
    var onResize: (() -> Void)?
    var onDrag: ((SidebarCardDrag) -> Void)?
    var place = SidebarCardPlace(anchor: .bottom, above: 0, below: 0)
    private var press: (start: NSPoint, dragging: Bool)?

    var text: UpdatedCardText? {
        didSet { if text != oldValue { apply() } }
    }

    private static var metrics: SidebarCardMetrics { SidebarRowTokens.current.card }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        headline.ink = .primary
        area.ink = .primary
        line.ink = .secondary
        [headline, area, line].forEach { $0.setAccessibilityElement(true) }
        [headline, area, line].forEach(addSubview)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    nonisolated override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // A new width wraps the words anew in this pass.
    override func setFrameSize(_ newSize: NSSize) {
        let rewraps = newSize.width != frame.width
        super.setFrameSize(newSize)
        if rewraps { needsLayout = true }
    }

    private func apply(copied: Bool = false) {
        guard let text else { return }
        headline.stringValue = copied ? "\(text.headline) · \(text.copied)" : text.headline
        headline.setAccessibilityLabel(text.headline)
        headline.setAccessibilityHelp(text.copyVersion)
        area.stringValue = text.area ?? ""
        area.isHidden = text.area == nil
        line.setAccessibilityLabel(text.line)
        lineShown = nil
        measured = nil
        setAccessibilityLabel(text.headline)
        needsLayout = true
        onResize?()
    }

    /// A label that wraps at its width with no line limit and never truncates (as the notice card's).
    private static func wrappingLabel(_ font: NSFont) -> ThemedLabel {
        let label = ThemedLabel(wrappingLabelWithString: "")
        label.font = font
        label.maximumNumberOfLines = 0
        label.lineBreakMode = .byWordWrapping
        label.truncatesLastVisibleLine = false
        label.isSelectable = false
        return label
    }

    /// One line's height in each font: the x centers on the headline's first line.
    private static var lineHeight: (title: CGFloat, body: CGFloat) {
        (ceil(Typography.cardTitle.boundingRectForFont.height), ceil(Typography.cardBody.boundingRectForFont.height))
    }

    /// The card's labels laid out `width` wide.
    struct Frames: Equatable {
        var headline = NSRect.zero
        var area = NSRect.zero
        var line = NSRect.zero
        /// The change line's first-line indent: past the area label.
        var indent: CGFloat = 0
        var height: CGFloat = 0
    }

    private struct MeasureKey: Equatable {
        var width: CGFloat
        var headline: String
        var area: String?
        /// The area label's one-line size.
        var areaSize: CGSize
        var line: String
        /// Every spacing and type size the frames are measured in, and the faces.
        var scale: [CGFloat]
        var faces: [String]
    }

    /// Padding, the headline's lines, the gap, the change line's lines, padding, `width` wide.
    func fittingHeight(width: CGFloat) -> CGFloat { frames(width: width).height }

    /// The headline row's middle from the card's top: the host centers its x there (its first line).
    var titleLineMid: CGFloat {
        text == nil ? 0 : Self.metrics.paddingY + Self.lineHeight.title / 2
    }

    /// The room the host's x takes at the headline row's end.
    private static var closeRoom: CGFloat { metrics.closeSide + Metrics.space1 }

    /// The frames at `width`, measured again only when the words, the width or a type size changes.
    func frames(width: CGFloat) -> Frames {
        let m = Self.metrics
        area.font = Typography.cardBody
        let key = MeasureKey(width: width, headline: headline.stringValue, area: area.isHidden ? nil : area.stringValue,
                             areaSize: area.isHidden ? .zero : CGSize(width: ceil(area.naturalSize.width), height: ceil(area.naturalSize.height)),
                             line: text?.line ?? "",
                             scale: [m.paddingX, m.paddingY, m.gap, m.closeSide, Metrics.space1, Typography.cardTitle.pointSize, Typography.cardBody.pointSize],
                             faces: [Typography.cardTitle.fontName, Typography.cardBody.fontName])
        if let measured, measured.key == key { return measured.frames }
        let frames = Self.measure(key, measuring: measuring)
        measured = (key, frames)
        return frames
    }

    /// Lays the words out `key.width` wide: the headline wraps short of the host's x, the change line spans the
    /// card's inner width with its first line indented past the area label.
    private static func measure(_ key: MeasureKey, measuring: ChromeLabel) -> Frames {
        let m = metrics, h = lineHeight, inner = max(0, key.width - 2 * m.paddingX)
        func height(_ string: NSAttributedString, font: NSFont, width: CGFloat) -> CGFloat {
            measuring.font = font
            measuring.attributedStringValue = string
            return ceil(measuring.size(forWidth: width).height)
        }
        var f = Frames()
        let titleWidth = max(0, inner - closeRoom)
        f.headline = NSRect(x: m.paddingX, y: m.paddingY, width: titleWidth,
                            height: max(h.title, height(NSAttributedString(string: key.headline), font: Typography.cardTitle, width: titleWidth)))
        let y = f.headline.maxY + m.gap
        if key.area != nil {
            let w = min(key.areaSize.width, inner)
            f.area = NSRect(x: m.paddingX, y: y, width: w, height: max(h.body, key.areaSize.height))
            f.indent = min(w + Metrics.space1 / 2, inner)
        }
        let body = lineText(key.line, indent: f.indent)
        f.line = NSRect(x: m.paddingX, y: y, width: inner, height: max(h.body, height(body, font: Typography.cardBody, width: inner)))
        f.height = ceil(f.line.maxY + m.paddingY)
        return f
    }

    /// The change line with its first line indented past the area label.
    private static func lineText(_ line: String, indent: CGFloat) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.firstLineHeadIndent = indent
        style.lineBreakMode = .byWordWrapping
        return NSAttributedString(string: line, attributes: [.paragraphStyle: style])
    }

    override func layout() {
        super.layout()
        headline.font = Typography.cardTitle
        area.font = Typography.cardBody
        line.font = Typography.cardBody
        let f = frames(width: bounds.width)
        headline.frame = f.headline
        area.frame = f.area
        let words = text?.line ?? ""
        if lineShown?.words != words || lineShown?.indent != f.indent {
            lineShown = (words, f.indent)
            line.attributedStringValue = Self.lineText(words, indent: f.indent)
        }
        line.frame = f.line
    }

    /// The words and indent ``line`` was last given.
    private var lineShown: (words: String, indent: CGFloat)?

    // MARK: Click to copy, drag to move

    override func hitTest(_ point: NSPoint) -> NSView? {
        // The labels draw; the card takes their clicks (copy, drag).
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
        // A click on the headline copies the version.
        if headline.frame.contains(convert(event.locationInWindow, from: nil)) { copyVersion() }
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
        apply(copied: true)
        // A new copy restarts the note's time.
        copiedUntil.schedule(after: .seconds(2)) { @MainActor [weak self] in self?.apply() }
    }
}
