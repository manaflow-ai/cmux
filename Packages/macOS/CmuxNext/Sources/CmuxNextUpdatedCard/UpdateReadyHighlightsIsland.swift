public import AppKit
import CmuxNextCompat
import CmuxNextDesign
public import CmuxNextSidebar
public import CmuxNextUpdater
import CmuxNextWakeups

/// The staged "Restart to Update" card's hover highlights popover, native: version-to-version header
/// (click to copy the full build), scrollable list of all changes in the update span, optional
/// collapsible "What's in this build" PR list, and pinned "See all changes →" / "Release Notes →"
/// footer. Paints no glass: sits inside the app's one hover card window (`SidebarUpdateCardView`).
@MainActor
public final class UpdateReadyHighlightsIsland: SidebarSurfaceIsland {
    private weak var updater: UpdaterService?
    private let ready = UpdateReadyHighlightsView()
    public var view: NSView { ready }
    public var onHeightChange: (() -> Void)?
    public var onAction: (() -> Void)?
    public var onDismiss: (() -> Void)?
    private var task: Task<Void, Never>?
    private let span = UpdateSpanNotes()
    private var highlights: UpdateHighlights?

    public var contentWidth: CGFloat { ready.preferredWidth }
    public var contentHeight: CGFloat { ready.text == nil ? 0 : ready.fittingHeight(width: contentWidth) }
    public var contentSettled: Bool { true }
    public var paintsOwnGlass: Bool { false }

    public init(updater: UpdaterService?) {
        self.updater = updater
        ready.onOpen = { [weak self] change in
            let focus = change.flatMap { ChangelogFocus(area: $0.group, entry: $0.title) }
            _ = self?.updater?.openStagedChangelog(focus: focus)
            self?.onAction?()
        }
        ready.onHeightChange = { [weak self] in self?.onHeightChange?() }
        if let initial = updater?.surfaceHighlights(updated: false) {
            highlights = initial
            render()
            span.load(initial.changelog, from: updater?.changelogNotes) { [weak self] in self?.render() }
        }
        // task-owner: the island's; cancelled in close().
        // main-hop-allow: observes staged update highlights only when an update stages or updates.
        task = Task { @MainActor [weak self] in
            for await highlights in ObservationStream({ [weak self] in self?.updater?.surfaceHighlights(updated: false) }) {
                guard let self else { return }
                self.highlights = highlights
                render()
                if let highlights { span.load(highlights.changelog, from: updater?.changelogNotes) { [weak self] in self?.render() } }
            }
        }
    }

    private func render() {
        let notes = span.notes
        ready.text = highlights.map { UpdatedCardText($0, background: false, span: notes) }
        onHeightChange?()
    }

    public func close() {
        task?.cancel()
        span.cancel()
    }
}

/// Flipped document container for the scrollable change list.
private final class FlippedDocumentView: NSView {
    nonisolated override var isFlipped: Bool { true }
}

/// The staged-update highlights popover's native view: pinned version header, scrollable changes
/// list, and pinned footer. Flipped.
@MainActor
final class UpdateReadyHighlightsView: NSView {
    static let maxWidth: CGFloat = 340
    private static var pad: CGFloat { Metrics.space3 }

    var onOpen: ((UpdatedCardText.Change?) -> Void)?
    var onHeightChange: (() -> Void)?
    var text: UpdatedCardText? {
        didSet { if text != oldValue { rebuild() } }
    }

    private let heading = ClickableButton()
    private let scrollView = OverlayScrollView()
    private let document = FlippedDocumentView()
    private var rows: [UpdatedNotesRow] = []
    private let prToggle = UpdatedCardLink()
    private var prExpanded = false
    private var prLabels: [ThemedLabel] = []
    private let footerHairline = HairlineView()
    private let more = ThemedLabel(font: Typography.cardCaption)
    private let seeAll = UpdatedCardLink()
    private let copiedUntil = DemandTimer(owner: "sidebar.update-ready.copied")
    private var copied = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        heading.isBordered = false
        heading.alignment = .left
        heading.focusRingType = .none
        heading.refusesFirstResponder = true
        heading.target = self
        heading.action = #selector(copyVersion)
        heading.setAccessibilityRole(.button)

        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.borderType = .noBorder
        scrollView.documentView = document
        SystemScrollers.followThin(scrollView)

        prToggle.isHidden = true
        prToggle.onPress = { [weak self] in self?.togglePullRequests() }
        document.addSubview(prToggle)

        more.ink = .tertiary
        seeAll.onPress = { [weak self] in self?.onOpen?(nil) }
        [heading, scrollView, footerHairline, more, seeAll].forEach(addSubview)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    nonisolated override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Menu width when listing changes or PRs; compact width when brief.
    var preferredWidth: CGFloat {
        guard let text else { return Self.maxWidth }
        if !text.changes.isEmpty || text.pullRequests?.isEmpty == false { return Self.maxWidth }
        let headWidth = ceil(heading.attributedTitle.size().width) + 2 * Self.pad
        let linkWidth = seeAll.fittingWidth + 2 * Self.pad
        let moreWidth = more.isHidden ? 0 : ceil(more.naturalSize.width) + 2 * Self.pad
        return min(Self.maxWidth, max(200, max(headWidth, max(linkWidth, moreWidth))))
    }

    private func rebuild() {
        rows.forEach { $0.removeFromSuperview() }
        rows = []
        prLabels.forEach { $0.removeFromSuperview() }
        prLabels = []
        prExpanded = false
        copied = false
        copiedUntil.cancel()
        guard let text else { return }
        applyHeading()
        rows = text.changes.map { change in
            let row = UpdatedNotesRow(change)
            row.onPress = { [weak self] in self?.onOpen?(change) }
            document.addSubview(row)
            return row
        }
        let prs = text.pullRequests.flatMap { $0.isEmpty ? nil : $0 }
        let hasPRs = prs != nil
        prToggle.isHidden = !hasPRs
        if let prs {
            updatePRToggleTitle(text, count: prs.count)
            var labels: [ThemedLabel] = []
            for group in prs.groups {
                let heading = ThemedLabel(wrappingLabelWithString: group.area ?? text.pullRequestsOther)
                heading.font = NSFontManager.shared.convert(Typography.cardCaption, toHaveTrait: .boldFontMask)
                heading.ink = .tertiary
                heading.maximumNumberOfLines = 1
                heading.isHidden = true
                document.addSubview(heading)
                labels.append(heading)
                for item in group.items {
                    let label = ThemedLabel(wrappingLabelWithString: "\(item.title) (#\(item.pr))")
                    label.font = Typography.cardCaption
                    label.ink = .secondary
                    label.maximumNumberOfLines = 2
                    label.isHidden = true
                    document.addSubview(label)
                    labels.append(label)
                }
            }
            prLabels = labels
        }
        let hasBody = !rows.isEmpty || hasPRs
        scrollView.isHidden = !hasBody
        footerHairline.isHidden = !hasBody
        more.stringValue = text.trailingMore ?? ""
        more.isHidden = more.stringValue.isEmpty
        seeAll.text = (hasBody ? text.seeAllChanges : text.releaseNotes) + " →"
        needsLayout = true
    }

    private func updatePRToggleTitle(_ text: UpdatedCardText, count: Int) {
        let chevron = prExpanded ? "▾ " : "▸ "
        prToggle.text = chevron + text.pullRequestsTitle + " (\(count))"
    }

    private func togglePullRequests() {
        guard let text, let prs = text.pullRequests, !prs.isEmpty else { return }
        prExpanded.toggle()
        updatePRToggleTitle(text, count: prs.count)
        for label in prLabels { label.isHidden = !prExpanded }
        needsLayout = true
        onHeightChange?()
    }

    private func applyHeading() {
        guard let text else { return }
        performWithTheme {
            let title = NSMutableAttributedString()
            let font = Typography.cardTitle
            if let from = text.shortFromVersion {
                title.append(NSAttributedString(string: from + " → ", attributes: [.font: font, .foregroundColor: Palette.textSecondary]))
            }
            title.append(NSAttributedString(string: text.shortVersion, attributes: [.font: font, .foregroundColor: Palette.textPrimary]))
            if copied {
                title.append(NSAttributedString(string: " · " + text.copied, attributes: [.font: Typography.cardCaption, .foregroundColor: Palette.textTertiary]))
            }
            heading.attributedTitle = title
            heading.setAccessibilityLabel(text.copyVersion)
        }
    }

    @objc private func copyVersion() {
        guard let text else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text.version, forType: .string)
        copied = true
        applyHeading()
        needsLayout = true
        onHeightChange?()
        copiedUntil.schedule(after: .seconds(2)) { @MainActor [weak self] in
            guard let self else { return }
            self.copied = false
            self.applyHeading()
            self.needsLayout = true
            self.onHeightChange?()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyHeading()
    }

    private var headerHeight: CGFloat { ceil(Typography.cardTitle.boundingRectForFont.height) }

    private func listHeight(width: CGFloat) -> CGFloat {
        let rowWidth = max(0, width - 2 * (Self.pad - Metrics.space1))
        var total: CGFloat = 0
        for row in rows { total += row.height(width: rowWidth) }
        if !prToggle.isHidden {
            if !rows.isEmpty { total += Metrics.space1 }
            total += UpdatedCardLink.height
            if prExpanded {
                let inner = max(0, width - 2 * Self.pad)
                for label in prLabels {
                    label.font = Typography.cardCaption
                    total += Metrics.space1 + ceil(label.size(forWidth: inner).height)
                }
            }
        }
        return total
    }

    func fittingHeight(width: CGFloat) -> CGFloat {
        guard text != nil else { return 0 }
        let pad = Self.pad
        let footHeight = UpdatedCardLink.height
        if rows.isEmpty, prToggle.isHidden {
            let moreH = more.isHidden ? 0 : ceil(more.naturalSize.height) + Metrics.space1
            return ceil(pad + headerHeight + Metrics.space2 + moreH + footHeight + pad)
        }
        let bodyH = listHeight(width: width)
        return ceil(pad + headerHeight + Metrics.space2 + bodyH + Metrics.space2 + 1 + Metrics.space2 + footHeight + pad)
    }

    override func layout() {
        super.layout()
        more.font = Typography.cardCaption
        applyHeading()
        let w = bounds.width, h = bounds.height, pad = Self.pad
        let headH = headerHeight
        heading.frame = NSRect(x: pad, y: pad, width: max(0, w - 2 * pad), height: headH)

        let footH = UpdatedCardLink.height
        let linkW = seeAll.fittingWidth
        if rows.isEmpty, prToggle.isHidden {
            var y = heading.frame.maxY + Metrics.space2
            if !more.isHidden {
                let mh = ceil(more.naturalSize.height)
                more.frame = NSRect(x: pad, y: y, width: max(0, w - 2 * pad), height: mh)
                y += mh + Metrics.space1
            }
            seeAll.frame = NSRect(x: pad - Metrics.space1, y: y, width: linkW, height: footH)
            return
        }

        let footY = max(heading.frame.maxY + Metrics.space2, h - pad - footH)
        let hairlineY = footY - Metrics.space2 - 1
        footerHairline.frame = NSRect(x: pad, y: hairlineY, width: max(0, w - 2 * pad), height: 1)
        seeAll.frame = NSRect(x: w - pad + Metrics.space1 - linkW, y: footY, width: linkW, height: footH)
        if !more.isHidden {
            let mh = ceil(more.naturalSize.height)
            more.frame = NSRect(x: pad, y: footY + (footH - mh) / 2, width: max(0, seeAll.frame.minX - pad - Metrics.space1), height: mh)
        }

        let scrollY = heading.frame.maxY + Metrics.space2
        let scrollH = max(0, hairlineY - Metrics.space2 - scrollY)
        scrollView.frame = NSRect(x: 0, y: scrollY, width: w, height: scrollH)

        let rowX = pad - Metrics.space1
        let rowW = max(0, w - 2 * rowX)
        var docY: CGFloat = 0
        for row in rows {
            let rh = row.height(width: rowW)
            row.frame = NSRect(x: rowX, y: docY, width: rowW, height: rh)
            docY += rh
        }
        if !prToggle.isHidden {
            if !rows.isEmpty { docY += Metrics.space1 }
            prToggle.frame = NSRect(x: rowX, y: docY, width: min(rowW, prToggle.fittingWidth), height: UpdatedCardLink.height)
            docY += UpdatedCardLink.height
            if prExpanded {
                let innerW = max(0, w - 2 * pad)
                for label in prLabels {
                    label.font = Typography.cardCaption
                    let lh = ceil(label.size(forWidth: innerW).height)
                    docY += Metrics.space1
                    label.frame = NSRect(x: pad, y: docY, width: innerW, height: lh)
                    docY += lh
                }
            }
        }
        document.frame = NSRect(x: 0, y: 0, width: w, height: max(docY, scrollH))
    }
}
