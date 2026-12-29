import AppKit
import CmuxNextDesign

/// What the person picks a page's screen share from, in the prompt bar (`BrowserPromptKind.screenShareSources`):
/// the Screen Sharing helper's displays and windows as rows, one selected (the main display first). A hairline
/// parts the displays from the windows, and one under a list that scrolls marks its edge above the buttons. Double
/// clicking a row shares it.
final class ScreenSharePickerView: NSView {
    /// The picked source's id.
    private(set) var selectedID: String?
    /// A row's double click: share it now.
    var onChoose: (() -> Void)?

    private let scroll = NSScrollView()
    private let rows = ScreenShareSourceRows()
    /// Under a list that scrolls: its edge, above the bar's buttons.
    private let edge = HairlineView()
    private var scrollHeight: NSLayoutConstraint?
    private let density = DensityBinding()
    private struct HeightKey: Equatable {
        let rowHeight: CGFloat
        let count: Int
        let hasGroups: Bool
        let groupGap: CGFloat
        let rowVersion: Int
    }

    private var count = 0
    private var hasGroups = false
    private var rowVersion = 0
    private var appliedHeightKey: HeightKey?
    var onUpdateHeight: (@MainActor () -> Void)?
    /// The list shows this many rows before it scrolls; the half row says there is more.
    private static let visibleRows: CGFloat = 5.5
    /// The space a hairline between the displays and the windows takes in the list (the line is centred in it).
    private static var groupGap: CGFloat { Metrics.space2 }

    /// A row's height: the control height on whole backing pixels, so a half-point density value never lays the rows
    /// out unevenly on a 1x display.
    private var rowHeight: CGFloat {
        let scale = max(window?.backingScaleFactor ?? 2, 1)
        return (BrowserMetrics.controlHeight * scale).rounded() / scale
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        rows.orientation = .vertical
        rows.alignment = .leading
        rows.spacing = 0
        rows.translatesAutoresizingMaskIntoConstraints = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.autohidesScrollers = true
        scroll.documentView = rows
        edge.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        addSubview(edge)
        let height = scroll.heightAnchor.constraint(equalToConstant: 0)
        scrollHeight = height
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor),
            // The rows start at the top of the list (a flipped document pinned to the clip view's top), so the main
            // display shows selected and the half row at the bottom says there is more.
            rows.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            rows.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            rows.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            edge.leadingAnchor.constraint(equalTo: leadingAnchor),
            edge.trailingAnchor.constraint(equalTo: trailingAnchor),
            edge.topAnchor.constraint(equalTo: scroll.bottomAnchor),
            edge.heightAnchor.constraint(equalToConstant: 1),
            height,
        ])
        density.update { [weak self] in self?.updateHeight() }
        density.start()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: (scrollHeight?.constant ?? 0) + (edge.isHidden ? 0 : 1))
    }

    func show(_ sources: [BrowserCaptureSource]) {
        let names = ScreenShareSourceNames(sources)
        selectedID = sources.first?.id
        rows.arrangedSubviews.forEach { $0.removeFromSuperview() }
        var previous: BrowserCaptureSource.Kind?
        hasGroups = false
        for source in sources {
            // The displays, a hairline, the windows.
            if source.kind == .window, previous == .display {
                let gap = ScreenShareGroupGap()
                rows.addArrangedSubview(gap)
                gap.widthAnchor.constraint(equalTo: rows.widthAnchor).isActive = true
                gap.heightAnchor.constraint(equalToConstant: Self.groupGap).isActive = true
                hasGroups = true
            }
            previous = source.kind
            let row = ScreenShareSourceRow(title: names.title(of: source), detail: names.detail(of: source), height: rowHeight)
            row.id = source.id
            row.target = self
            row.action = #selector(rowPicked(_:))
            rows.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: rows.widthAnchor).isActive = true
        }
        count = sources.count
        rowVersion &+= 1
        updateRows()
        updateHeight()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateHeight()
    }

    /// The rows' and the list's heights: every row up to 5.5 (and the group gap), then it scrolls.
    private func updateHeight() {
        let rowHeight = rowHeight
        let groupGap = Self.groupGap
        let key = HeightKey(rowHeight: rowHeight, count: count, hasGroups: hasGroups, groupGap: groupGap, rowVersion: rowVersion)
        guard appliedHeightKey != key else { return }
        appliedHeightKey = key
        for case let row as ScreenShareSourceRow in rows.arrangedSubviews {
            if row.height.constant != rowHeight { row.height.constant = rowHeight }
        }
        let scrolls = CGFloat(count) > Self.visibleRows
        let nextHeight = rowHeight * min(CGFloat(count), Self.visibleRows) + (hasGroups ? groupGap : 0)
        if scrollHeight?.constant != nextHeight { scrollHeight?.constant = nextHeight }
        if scroll.hasVerticalScroller != scrolls { scroll.hasVerticalScroller = scrolls }
        if edge.isHidden != !scrolls { edge.isHidden = !scrolls }
        invalidateIntrinsicContentSize()
        onUpdateHeight?()
    }

    @objc private func rowPicked(_ sender: ScreenShareSourceRow) {
        selectedID = sender.id
        updateRows()
        if NSApp.currentEvent?.clickCount == 2 { onChoose?() }
    }

    private func updateRows() {
        for case let row as ScreenShareSourceRow in rows.arrangedSubviews { row.isSelected = row.id == selectedID }
    }
}

/// The list picker's rows, top down: flipped, so the scroll view shows the first rows, not the last.
private final class ScreenShareSourceRows: NSStackView {
    override var isFlipped: Bool { true }
}
