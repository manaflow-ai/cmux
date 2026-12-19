public import AppKit
import CmuxNextDesign

/// Virtualized native `NSTableView` timeline rendering ordered channel messages and live collaboration
/// metadata updates with cell reuse, tabular timestamps/sequence numbers, and zero layout jitter.
final class CollabTimelineView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    var onLoadMore: (() -> Void)?

    private let scrollView = NSScrollView()
    private let tableView = NSTableView()
    private let loadMoreBar = NSView()
    private let loadMoreButton = CollabChromeButton(title: CollabStrings.loadEarlier, symbolName: "clock.arrow.circlepath")
    private var loadMoreHeight: NSLayoutConstraint?

    private var events: [CollabChannelEvent] = []
    private let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .none
        f.timeStyle = .short
        return f
    }()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        buildLayout()
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyTheme()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
    }

    private func buildLayout() {
        loadMoreBar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(loadMoreBar)

        loadMoreButton.translatesAutoresizingMaskIntoConstraints = false
        loadMoreButton.onPress = { [weak self] in self?.onLoadMore?() }
        loadMoreBar.addSubview(loadMoreButton)

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("collab.timeline.col"))
        col.resizingMask = .autoresizingMask
        tableView.addTableColumn(col)
        tableView.headerView = nil
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .none
        tableView.intercellSpacing = NSSize(width: 0, height: Metrics.space1)
        tableView.usesAutomaticRowHeights = true
        tableView.dataSource = self
        tableView.delegate = self

        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scrollView)

        let barHeight = loadMoreBar.heightAnchor.constraint(equalToConstant: 0)
        loadMoreHeight = barHeight
        loadMoreBar.isHidden = true

        NSLayoutConstraint.activate([
            loadMoreBar.topAnchor.constraint(equalTo: topAnchor),
            loadMoreBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            loadMoreBar.trailingAnchor.constraint(equalTo: trailingAnchor),
            barHeight,

            loadMoreButton.centerXAnchor.constraint(equalTo: loadMoreBar.centerXAnchor),
            loadMoreButton.centerYAnchor.constraint(equalTo: loadMoreBar.centerYAnchor),
            loadMoreButton.heightAnchor.constraint(equalToConstant: 26),

            scrollView.topAnchor.constraint(equalTo: loadMoreBar.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    /// Updates displayed events and auto-scrolls to the newest row when new messages arrive.
    func update(events: [CollabChannelEvent], hasMore: Bool) {
        let wasAtBottom = isNearBottom()
        let previousCount = self.events.count
        self.events = events
        loadMoreBar.isHidden = !hasMore
        loadMoreHeight?.constant = hasMore ? 36 : 0
        // visible-only: NSTableView virtualizes rows and only realizes visible viewport cells
        tableView.reloadData()
        if !events.isEmpty && (previousCount == 0 || (events.count > previousCount && wasAtBottom)) {
            tableView.scrollRowToVisible(events.count - 1)
        }
    }

    private func isNearBottom() -> Bool {
        guard let doc = scrollView.documentView else { return true }
        let visible = scrollView.contentView.bounds
        return visible.maxY >= doc.bounds.maxY - 48
    }

    func applyTheme() {
        performWithTheme {
            layer?.backgroundColor = NSColor.clear.cgColor
            loadMoreButton.applyTheme()
            tableView.enumerateAvailableRowViews { rowView, _ in
                if let cell = rowView.view(atColumn: 0) as? CollabEventCellView {
                    cell.applyTheme()
                }
            }
        }
    }

    // MARK: - NSTableViewDataSource / NSTableViewDelegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        events.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row >= 0, row < events.count else { return nil }
        let event = events[row]
        let identifier = NSUserInterfaceItemIdentifier("collab.event.cell")
        let cell = (tableView.makeView(withIdentifier: identifier, owner: self) as? CollabEventCellView)
            ?? CollabEventCellView(identifier: identifier)
        let timestamp = timeFormatter.string(from: event.createdAt)
        cell.configure(event: event, timestamp: timestamp)
        return cell
    }
}

/// Reusable timeline cell rendering either a channel chat message or an opaque collaboration update pill.
final class CollabEventCellView: NSTableCellView {
    private let avatarView = NSView()
    private let avatarLabel = NSTextField(labelWithString: "")
    private let authorLabel = NSTextField(labelWithString: "")
    private let metaLabel = NSTextField(labelWithString: "")
    private let bodyLabel = NSTextField(wrappingLabelWithString: "")
    private let collabPill = NSView()
    private let collabPillLabel = NSTextField(labelWithString: "")
    private let deliveryLabel = NSTextField(labelWithString: "")
    private var isCollaborationEvent = false
    private var isChiefActor = false
    private var deliveryState: CollabChannelEvent.DeliveryState = .sent

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        wantsLayer = true
        buildLayout()
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func buildLayout() {
        avatarView.wantsLayer = true
        avatarView.layer?.cornerRadius = Metrics.controlCornerRadius
        avatarView.layer?.cornerCurve = .continuous
        avatarView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(avatarView)

        avatarLabel.font = Typography.caption
        avatarLabel.alignment = .center
        avatarLabel.translatesAutoresizingMaskIntoConstraints = false
        avatarView.addSubview(avatarLabel)

        authorLabel.font = Typography.bodyEmphasized
        authorLabel.lineBreakMode = .byTruncatingTail
        authorLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(authorLabel)

        metaLabel.font = Typography.captionDigits
        metaLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(metaLabel)

        deliveryLabel.font = Typography.caption
        deliveryLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(deliveryLabel)

        bodyLabel.font = Typography.body
        bodyLabel.isSelectable = true
        bodyLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bodyLabel)

        collabPill.wantsLayer = true
        collabPill.layer?.cornerRadius = Metrics.controlCornerRadius
        collabPill.layer?.cornerCurve = .continuous
        collabPill.layer?.borderWidth = Metrics.lineWidth(1)
        collabPill.translatesAutoresizingMaskIntoConstraints = false
        addSubview(collabPill)

        collabPillLabel.font = Typography.captionDigits
        collabPillLabel.lineBreakMode = .byTruncatingTail
        collabPillLabel.translatesAutoresizingMaskIntoConstraints = false
        collabPill.addSubview(collabPillLabel)

        NSLayoutConstraint.activate([
            avatarView.topAnchor.constraint(equalTo: topAnchor, constant: Metrics.space2),
            avatarView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Metrics.space4),
            avatarView.widthAnchor.constraint(equalToConstant: 28),
            avatarView.heightAnchor.constraint(equalToConstant: 28),

            avatarLabel.centerXAnchor.constraint(equalTo: avatarView.centerXAnchor),
            avatarLabel.centerYAnchor.constraint(equalTo: avatarView.centerYAnchor),

            authorLabel.topAnchor.constraint(equalTo: topAnchor, constant: Metrics.space2),
            authorLabel.leadingAnchor.constraint(equalTo: avatarView.trailingAnchor, constant: Metrics.space2),

            metaLabel.centerYAnchor.constraint(equalTo: authorLabel.centerYAnchor),
            metaLabel.leadingAnchor.constraint(equalTo: authorLabel.trailingAnchor, constant: Metrics.space2),

            deliveryLabel.centerYAnchor.constraint(equalTo: authorLabel.centerYAnchor),
            deliveryLabel.leadingAnchor.constraint(equalTo: metaLabel.trailingAnchor, constant: Metrics.space2),
            deliveryLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -Metrics.space4),

            bodyLabel.topAnchor.constraint(equalTo: authorLabel.bottomAnchor, constant: 3),
            bodyLabel.leadingAnchor.constraint(equalTo: authorLabel.leadingAnchor),
            bodyLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Metrics.space4),
            bodyLabel.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -Metrics.space2),

            collabPill.topAnchor.constraint(equalTo: authorLabel.bottomAnchor, constant: 4),
            collabPill.leadingAnchor.constraint(equalTo: authorLabel.leadingAnchor),
            collabPill.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -Metrics.space4),
            collabPill.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -Metrics.space2),
            collabPill.heightAnchor.constraint(equalToConstant: 24),

            collabPillLabel.leadingAnchor.constraint(equalTo: collabPill.leadingAnchor, constant: Metrics.space2),
            collabPillLabel.trailingAnchor.constraint(equalTo: collabPill.trailingAnchor, constant: -Metrics.space2),
            collabPillLabel.centerYAnchor.constraint(equalTo: collabPill.centerYAnchor),

            heightAnchor.constraint(greaterThanOrEqualToConstant: 46),
        ])
    }

    func configure(event: CollabChannelEvent, timestamp: String) {
        isChiefActor = event.isChiefActor
        let member = CollabPresenceMember(id: event.actorID, displayName: event.actorDisplayName)
        avatarLabel.stringValue = isChiefActor ? "Ch" : member.monogram
        authorLabel.stringValue = event.actorDisplayName
        let seqSuffix = event.seq > 0 ? " · #\(event.seq)" : ""
        let roleSuffix = isChiefActor ? " · Chief" : ""
        metaLabel.stringValue = "\(timestamp)\(seqSuffix)\(roleSuffix)"
        deliveryState = event.deliveryState

        switch event.deliveryState {
        case .sending:
            deliveryLabel.stringValue = CollabStrings.deliverySending
            deliveryLabel.isHidden = false
        case .failed:
            deliveryLabel.stringValue = CollabStrings.deliveryFailed
            deliveryLabel.isHidden = false
        case .sent:
            deliveryLabel.stringValue = ""
            deliveryLabel.isHidden = true
        }

        switch event.body {
        case let .message(text):
            isCollaborationEvent = false
            bodyLabel.stringValue = text
            bodyLabel.isHidden = false
            collabPill.isHidden = true
        case let .collaboration(update):
            isCollaborationEvent = true
            let rangeText = update.selection.map { " (\($0.start)–\($0.end))" } ?? ""
            collabPillLabel.stringValue = "\(update.resourceID) · \(update.operation)\(rangeText)"
            bodyLabel.stringValue = ""
            bodyLabel.isHidden = true
            collabPill.isHidden = false
        case let .presence(presenceState):
            isCollaborationEvent = true
            collabPillLabel.stringValue = CollabStrings.presenceLabel(presenceState)
            bodyLabel.stringValue = ""
            bodyLabel.isHidden = true
            collabPill.isHidden = false
        }
        applyTheme()
    }

    func applyTheme() {
        performWithTheme {
            avatarView.layer?.backgroundColor = (isChiefActor ? Palette.selectionFill : Palette.hoverFill).cgColor
            avatarLabel.textColor = Palette.textPrimary
            authorLabel.textColor = Palette.textPrimary
            metaLabel.textColor = Palette.textTertiary
            bodyLabel.textColor = Palette.textPrimary
            collabPill.layer?.backgroundColor = Palette.chromeBackground.cgColor
            collabPill.layer?.borderColor = Palette.separator.cgColor
            collabPillLabel.textColor = isCollaborationEvent ? Palette.textSecondary : Palette.textPrimary
            deliveryLabel.textColor = deliveryState == .failed ? Palette.danger : Palette.textTertiary
        }
    }
}
