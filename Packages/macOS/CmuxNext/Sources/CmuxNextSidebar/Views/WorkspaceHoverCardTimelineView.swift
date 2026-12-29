import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// The workspace hover card's history (u3320): one line per moment, newest first, a time column
/// and an icon column, the prompt or what happened beside them. It scrolls past `maxHeight`; the
/// card window ignores the mouse, so the hover card coordinator hands it the wheel
/// (`HoverCardPanel.scrollCard`).
///
/// The lines are laid out by frame, each text measured once at its wrap width: a card slides
/// to every row the pointer crosses while it shows, and the history's lines as stack views
/// under constraints cost about 7 ms of main thread per row crossed (twenty wrapping lines
/// solved by `fittingSize`, then again by the card's fit), so the row's hover trailed the
/// pointer (Lawrence 2026-10-21, "there's lag here fix it"). The view itself keeps its header
/// and the scroll view's height under constraints.
final class WorkspaceHoverCardTimelineView: NSView {
    private struct ColorKey: Equatable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        init?(_ color: NSColor) {
            guard let resolved = color.usingColorSpace(.extendedSRGB) else { return nil }
            red = resolved.redComponent
            green = resolved.greenComponent
            blue = resolved.blueComponent
            alpha = resolved.alphaComponent
        }
    }

    private struct ColorsKey: Equatable {
        let primary: ColorKey
        let secondary: ColorKey
        let lit: ColorKey
        let kinds: [SidebarTimelineEntry.Kind]
        let rowCount: Int
        let scale: CGFloat
    }

    private struct LayoutKey: Equatable {
        let entries: [SidebarTimelineEntry]
        let width: CGFloat
        let textLines: Int
        let space2: CGFloat
        let bodyFont: NSFont
        let captionFont: NSFont
    }

    private static var iconSize: CGFloat { 12 }
    private static var timeColumn: CGFloat { 54 }

    let scrollView = OverlayScrollView()
    private let header = ChromeLabel(labelWithString: "")
    private let document = FlippedDocumentView()
    private var heightConstraint: NSLayoutConstraint?
    private var rows: [Line] = []
    private var entries: [SidebarTimelineEntry] = []
    /// What the lines were last laid out for: the same entries, width and line limit only
    /// rewrite their times.
    private var laidOut: LayoutKey?
    private(set) var cachedIcons: [SidebarTimelineEntry.Kind: NSImage] = [:]
    private var appliedColorsKey: ColorsKey?
    var resolveIcon: @MainActor (IconName, CGFloat) -> NSImage? = { NSImage.icon($0, size: $1) }
    var onLayoutRows: (@MainActor () -> Void)?
    var onApplyColors: (@MainActor () -> Void)?

    /// One history line's views, placed by frame in the document.
    private struct Line {
        let time: ChromeLabel
        let icon: NSImageView
        let text: ChromeLabel
        var views: [NSView] { [time, icon, text] }
    }

    init() {
        super.init(frame: .zero)
        header.font = Typography.caption
        header.stringValue = Strings.timelineHeader
        header.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = document
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        SystemScrollers.followThin(scrollView)
        scrollView.verticalScrollElasticity = .none
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(header)
        addSubview(scrollView)
        let height = scrollView.heightAnchor.constraint(equalToConstant: 0)
        heightConstraint = height
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor),
            header.leadingAnchor.constraint(equalTo: leadingAnchor),
            header.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: header.bottomAnchor, constant: Metrics.space2),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
            height,
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The text of each shown line ("2:03 PM Fix the build"), newest first (tests, `debug.hover_cards`).
    var lines: [String] {
        rows.prefix(entries.count).map { [$0.time.stringValue, $0.text.stringValue].joined(separator: " ") }
    }

    /// How far the history is scrolled from its top.
    var scrollOffset: CGFloat { scrollView.contentView.bounds.origin.y }

    private func cachedIcon(for kind: SidebarTimelineEntry.Kind) -> NSImage? {
        if let cached = cachedIcons[kind] { return cached }
        guard let image = resolveIcon(Self.icon(kind), Self.iconSize) else { return nil }
        cachedIcons[kind] = image
        return image
    }

    /// Shows `entries` at `width`; the list is at most `maxHeight` tall and scrolls past it.
    /// `textLines` is how many lines a prompt may wrap to. A new set of entries scrolls to the top.
    func configure(_ entries: [SidebarTimelineEntry], width: CGFloat, maxHeight: CGFloat, textLines: Int, now: Date) {
        let changed = entries != self.entries
        self.entries = entries
        while rows.count < entries.count { addRow() }
        for (index, row) in rows.enumerated() {
            let entry = index < entries.count ? entries[index] : nil
            let hidden = entry == nil
            for view in row.views where view.isHidden != hidden { view.isHidden = hidden }
            guard let entry else { continue }
            let nextTime = WorkspaceHoverCardContent.timelineTime(entry.date, now: now)
            if row.time.stringValue != nextTime { row.time.stringValue = nextTime }
        }
        let space2 = Metrics.space2
        let bodyFont = Typography.body
        let captionFont = Typography.caption
        let layoutKey = LayoutKey(
            entries: entries,
            width: width,
            textLines: textLines,
            space2: space2,
            bodyFont: bodyFont,
            captionFont: captionFont
        )
        if laidOut == layoutKey {
            // Only the times can have moved, and a time sits in its fixed column.
            let nextHeight = min(document.frame.height, maxHeight)
            if heightConstraint?.constant != nextHeight { heightConstraint?.constant = nextHeight }
            return applyColors()
        }
        laidOut = layoutKey
        let textX = Self.timeColumn + Self.iconSize + 2 * space2
        let textWidth = max(0, width - textX)
        let iconBaseline = bodyFont.iconBaselineOffsetFromTop(iconHeight: Self.iconSize)
        var y: CGFloat = 0
        for (index, entry) in entries.enumerated() {
            let row = rows[index]
            if row.text.font != bodyFont { row.text.font = bodyFont }
            let nextIcon = cachedIcon(for: entry.kind)
            if row.icon.image !== nextIcon { row.icon.image = nextIcon }
            let nextText = Strings.timelineText(entry)
            if row.text.stringValue != nextText { row.text.stringValue = nextText }
            let maxLines = entry.kind == .prompt || entry.kind == .waiting ? textLines : 1
            if row.text.maximumNumberOfLines != maxLines { row.text.maximumNumberOfLines = maxLines }
            if row.text.preferredMaxLayoutWidth != textWidth { row.text.preferredMaxLayoutWidth = textWidth }
            let text = row.text.size(forWidth: textWidth)
            let time = row.time.size(forWidth: Self.timeColumn)
            // The time on the text's first baseline; the icon centered on that line's capitals, as
            // every hover card icon (`NSFont.iconBaselineOffsetFromTop`), not standing on the baseline.
            let baseline = row.text.firstBaselineOffsetFromTop
            let timeY = y + max(0, baseline - row.time.firstBaselineOffsetFromTop)
            let iconY = y + max(0, baseline - iconBaseline)
            let textFrame = CGRect(x: textX, y: y, width: textWidth, height: text.height)
            if row.text.frame != textFrame { row.text.frame = textFrame }
            let timeFrame = CGRect(x: 0, y: timeY, width: Self.timeColumn, height: time.height)
            if row.time.frame != timeFrame { row.time.frame = timeFrame }
            let iconFrame = CGRect(x: Self.timeColumn + space2, y: iconY, width: Self.iconSize, height: Self.iconSize)
            if row.icon.frame != iconFrame { row.icon.frame = iconFrame }
            y = max(y + text.height, timeY + time.height, iconY + Self.iconSize)
            if index < entries.count - 1 { y += space2 }
        }
        let content = y.rounded(.up)
        let documentFrame = CGRect(x: 0, y: 0, width: width, height: content)
        if document.frame != documentFrame { document.frame = documentFrame }
        let nextHeight = min(content, maxHeight)
        if heightConstraint?.constant != nextHeight { heightConstraint?.constant = nextHeight }
        if changed { scrollView.contentView.scroll(to: .zero) }
        onLayoutRows?()
        applyColors()
    }

    static func icon(_ kind: SidebarTimelineEntry.Kind) -> IconName {
        switch kind {
        case .prompt: .composerSend
        case .started: .statusRunning
        case .waiting: .statusNeedsinput
        case .finished: .statusSuccess
        case .failed: .statusError
        }
    }

    private func addRow() {
        let time = ChromeLabel(labelWithString: "")
        time.font = Typography.system(.monospacedDigit, size: Typography.caption.pointSize, weight: .regular)
        time.alignment = .right
        let icon = NSImageView()
        let text = ChromeLabel(wrappingLabelWithString: "")
        text.font = Typography.body
        text.lineBreakMode = .byWordWrapping
        text.truncatesLastVisibleLine = true
        let line = Line(time: time, icon: icon, text: text)
        line.views.forEach(document.addSubview)
        rows.append(line)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    /// Recolors in this view's theme scope, skipping redundant writes when colors and row kinds are unchanged.
    func applyColors() {
        let scale = window?.backingScaleFactor ?? 2
        performWithTheme {
            let primary = Palette.textPrimary
            let secondary = Palette.textSecondary
            let lit = Palette.litGlyph
            let key: ColorsKey?
            if let primaryKey = ColorKey(primary),
               let secondaryKey = ColorKey(secondary),
               let litKey = ColorKey(lit) {
                key = ColorsKey(
                    primary: primaryKey,
                    secondary: secondaryKey,
                    lit: litKey,
                    kinds: entries.map(\.kind),
                    rowCount: rows.count,
                    scale: scale
                )
            } else {
                key = nil
            }
            if let key, appliedColorsKey == key { return }
            header.textColor = secondary
            for (index, row) in rows.enumerated() {
                let entry = index < entries.count ? entries[index] : nil
                row.time.textColor = secondary
                row.icon.contentTintColor = entry?.kind == .waiting ? lit : secondary
                // What the person said reads in the primary ink, what happened in the secondary.
                row.text.textColor = entry?.kind == .prompt ? primary : secondary
            }
            appliedColorsKey = key
            onApplyColors?()
        }
    }
}

/// A document view whose origin is its top, so the newest line sits at the top of the list.
private final class FlippedDocumentView: NSView {
    override var isFlipped: Bool { true }
}
