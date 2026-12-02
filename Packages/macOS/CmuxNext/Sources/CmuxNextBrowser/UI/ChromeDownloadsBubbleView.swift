public import AppKit
public import CmuxNextDesign
import CmuxNextIcons
import CmuxNextWakeups

/// The toolbar's downloads bubble as Chrome 156 draws it (download_bubble_primary_view.cc, download_bubble_row_view.cc;
/// measured on Chrome 156.0.8078.80, lane R references `D-done-bubble`, `D-inprogress-bubble`, `D-done-autobubble`,
/// `D-dangerous-autobubble`, light and dark, 2x): a 320 pt card with "Recent Download History" and Close, one row per
/// download (its file icon, the name, a status line, the row's buttons on hover, a progress line while it runs), and
/// "Full Download History". The partial bubble (a download finished by itself) is the rows alone.
///
/// Engine-neutral: the App gives it the downloads and what each button does (``Actions``). With Chrome's materials
/// (``ChromeBubbleColors/drawsChrome``) it draws Chrome's colours on an opaque card; in a glass look it draws the
/// theme's inks on the menu glass.
public final class ChromeDownloadsBubbleView: NSView {
    /// Chrome's numbers, in points (the references are 2x: px / 2).
    public enum Chrome {
        /// `kSmallDialogWidth`.
        public static let width: CGFloat = 320
        public static let headerHeight: CGFloat = 48
        public static let footerHeight: CGFloat = 44
        public static let rowHeight: CGFloat = 52
        /// A running download's row: the 3 pt progress line under its text, then 8.
        public static let progressRowHeight: CGFloat = 63
        /// The partial bubble's padding above and below its rows.
        public static let partialPadding: CGFloat = 8
        /// The list scrolls past this (`kMaxHeightForRowList`).
        public static let maxListHeight: CGFloat = 450
        static let inset: CGFloat = 20
        static let titleCapTop: CGFloat = 22.5
        static let closeCenter = CGPoint(x: 289.75, y: 26)
        static let iconLeading: CGFloat = 26
        static let iconTop: CGFloat = 12
        static let iconSize: CGFloat = 20
        static let textLeading: CGFloat = 60
        static let nameCapTop: CGFloat = 13.5
        static let statusCapTop: CGFloat = 32.5
        static let statusSize: CGFloat = 12
        /// Row buttons: 28 pt circles with a 20 pt glyph, centres from the left of the row.
        static let buttonSize: CGFloat = 28
        static let buttonIcon: CGFloat = 20
        static let buttonCenters: [CGFloat] = [249.75, 285.75]
        static let buttonCenterY: CGFloat = 22.5
        static let progressTop: CGFloat = 52
        static let progressHeight: CGFloat = 3
        static let footerCenterY: CGFloat = 18
    }

    /// What the bubble's rows and buttons do (the App's handlers).
    public struct Actions {
        public var open: (BrowserDownload) -> Void = { _ in }
        public var reveal: (BrowserDownload) -> Void = { _ in }
        public var togglePause: (BrowserDownload) -> Void = { _ in }
        public var cancel: (BrowserDownload) -> Void = { _ in }
        public var retry: (BrowserDownload) -> Void = { _ in }
        public var close: () -> Void = {}
        public var fullHistory: () -> Void = {}
        /// The finished file a row opens and drags out (nil before it lands or once it is gone).
        public var file: (BrowserDownload) -> URL? = { _ in nil }
        /// The row's right-click menu.
        public var menu: (BrowserDownload) -> NSMenu? = { _ in nil }
        /// The row's file-type icon.
        public var icon: (BrowserDownload) -> NSImage = { _ in NSImage() }
        /// The status line of a download that ended without its file (failed, cancelled, blocked) or is paused.
        public var endedStatus: (BrowserDownload) -> String = { _ in "" }
        /// The pointer went into the bubble (it then stays open).
        public var pointerEntered: () -> Void = {}
        public var labels = Labels()
        public init() {}
    }

    /// The buttons' names (VoiceOver, tooltips): the App's strings.
    public struct Labels {
        public var showInFinder = "", open = "", pause = "", resume = "", cancel = "", retry = "", empty = ""
        public init() {}
        public init(showInFinder: String, open: String, pause: String, resume: String, cancel: String, retry: String, empty: String) {
            (self.showInFinder, self.open, self.pause, self.resume) = (showInFinder, open, pause, resume)
            (self.cancel, self.retry, self.empty) = (cancel, retry, empty)
        }
    }

    public var actions = Actions() {
        didSet { rebuild() }
    }
    /// The partial bubble: rows only, no header or footer.
    public private(set) var partial = false
    private var downloads: [BrowserDownload] = []
    private let titleLabel = NSTextField(labelWithString: Strings.downloadsTitle)
    private let closeButton = ChromeImageButton(icon: .browserToolbarClose, size: 16, label: Strings.bubbleClose,
                                                id: "browser.downloads.close")
    private let footer = ChromeDownloadsFooterRow()
    private let emptyLabel = NSTextField(labelWithString: "")
    private let scroll = NSScrollView()
    private let list = FlippedView()
    private var rows: [ChromeDownloadRowView] = []

    public override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = ChromeBubbleMetrics.bubbleRadius // radius-allow: Chrome's bubble corner (kDialogRadius)
        layer?.cornerCurve = .circular
        layer?.masksToBounds = true
        titleLabel.font = ChromeBubbleMetrics.titleFont
        closeButton.ink = { ChromeBubbleColors.current.onSurfaceSubtle }
        closeButton.target = self
        closeButton.action = #selector(closeClicked)
        footer.onClick = { [weak self] in self?.actions.fullHistory() }
        emptyLabel.font = ChromeBubbleMetrics.font
        emptyLabel.alignment = .center
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.documentView = list
        for view in [titleLabel, closeButton, scroll, emptyLabel, footer] as [NSView] { addSubview(view) }
        setAccessibilityIdentifier("browser.downloads.popup")
        applyColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    public override var isFlipped: Bool { true }

    /// Ended downloads a closed bubble showed: the partial bubble lists only the others (Chrome's partial view).
    private var seen: Set<UUID> = []
    /// Ended downloads the open bubble shows; they become `seen` when it closes (a resize keeps them).
    private var shownOpen: Set<UUID> = []

    /// Chrome's rows from `all` (newest first): all of them, or (the partial bubble) the ended ones no closed bubble
    /// showed ended, else the newest. Only ended rows become seen: a row shown running comes back once it ends.
    public func showDownloads(_ all: [BrowserDownload], partial: Bool) {
        let rows = partial ? all.filter { (!seen.contains($0.id) || shownOpen.contains($0.id)) && $0.status != .inProgress } : all
        let chosen = rows.isEmpty ? Array(all.prefix(1)) : rows
        show(chosen, partial: partial)
        shownOpen.formUnion(chosen.filter { $0.status != .inProgress }.map(\.id))
    }

    /// The bubble closed: what it showed ended is seen.
    public func bubbleClosed() {
        seen.formUnion(shownOpen)
        shownOpen = []
    }

    /// Shows `downloads` (newest first); `partial` is the auto bubble's rows-only look.
    public func show(_ downloads: [BrowserDownload], partial: Bool) {
        let same = downloads.count == self.downloads.count && zip(downloads, self.downloads).allSatisfy { $0 === $1 }
        self.downloads = downloads
        let changedLook = partial != self.partial
        self.partial = partial
        if !same || changedLook { rebuild() }
    }

    /// The card size for the rows shown now.
    public var preferredSize: CGSize {
        let listHeight = min(Chrome.maxListHeight, rows.reduce(0) { $0 + $1.preferredHeight })
        if partial { return CGSize(width: Chrome.width, height: listHeight + Chrome.partialPadding * 2) }
        let body = rows.isEmpty ? Chrome.rowHeight : listHeight
        return CGSize(width: Chrome.width, height: Chrome.headerHeight + body + Chrome.footerHeight)
    }

    /// `debug.downloads`: after `hover` (a row index, newest first; -1 none) shows that row's buttons as the pointer
    /// does, the bubble as JSON: partial or not, its card `frame` (screen points) and each row's name, status, buttons.
    public func debugJSON(hover: Int?, frame: CGRect?) -> Data? {
        if let hover {
            for (index, row) in rows.enumerated() { row.setHovering(index == hover) }
            layoutSubtreeIfNeeded()
        }
        let object: [String: Any] = [
            "partial": partial,
            "frame": frame.map { [$0.minX, $0.minY, $0.width, $0.height] } ?? [],
            "rows": rows.map { ["filename": $0.download.filename, "status": $0.statusText, "buttons": $0.buttonIDs] },
        ]
        return try? JSONSerialization.data(withJSONObject: object)
    }

    private func rebuild() {
        rows.forEach { $0.removeFromSuperview() }
        rows = downloads.map { ChromeDownloadRowView(download: $0, actions: actions) }
        rows.forEach(list.addSubview)
        emptyLabel.stringValue = actions.labels.empty
        titleLabel.isHidden = partial
        closeButton.isHidden = partial
        footer.isHidden = partial
        emptyLabel.isHidden = partial || !rows.isEmpty
        needsLayout = true
    }

    @objc private func closeClicked() { actions.close() }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    public override func mouseEntered(with event: NSEvent) { actions.pointerEntered() }

    public override func layout() {
        super.layout()
        let titleFont = ChromeBubbleMetrics.titleFont
        let titleHeight = ceil(titleLabel.intrinsicContentSize.height)
        titleLabel.frame = CGRect(x: Chrome.inset - 2, y: Chrome.titleCapTop - (titleFont.ascender - titleFont.capHeight),
                                  width: Chrome.closeCenter.x - 14 - Chrome.inset, height: titleHeight)
        closeButton.frame = CGRect(x: Chrome.closeCenter.x - 12, y: Chrome.closeCenter.y - 12, width: 24, height: 24)
        let top = partial ? Chrome.partialPadding : Chrome.headerHeight
        var y: CGFloat = 0
        for row in rows {
            row.frame = CGRect(x: 0, y: y, width: bounds.width, height: row.preferredHeight)
            y += row.preferredHeight
        }
        list.frame = CGRect(x: 0, y: 0, width: bounds.width, height: y)
        let listHeight = min(Chrome.maxListHeight, y)
        scroll.frame = CGRect(x: 0, y: top, width: bounds.width, height: listHeight)
        let emptyHeight = ceil(emptyLabel.intrinsicContentSize.height)
        emptyLabel.frame = CGRect(x: Chrome.inset, y: top + (Chrome.rowHeight - emptyHeight) / 2, width: bounds.width - Chrome.inset * 2,
                                  height: emptyHeight)
        footer.frame = CGRect(x: 0, y: bounds.height - Chrome.footerHeight, width: bounds.width, height: Chrome.footerHeight)
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
    }

    public func applyColors() {
        performWithTheme {
            let colors = ChromeBubbleColors.current
            layer?.backgroundColor = ChromeBubbleColors.drawsChrome ? colors.surface.cgColor : nil
            titleLabel.textColor = colors.onSurface
            emptyLabel.textColor = colors.onSurfaceSubtle
            closeButton.applyColors()
        }
        footer.applyColors()
        rows.forEach { $0.applyColors() }
    }
}

/// A flipped container (the row list).
final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// The bubble's footer: "Full Download History" and the external-link glyph, the whole row a button.
final class ChromeDownloadsFooterRow: NSView {
    var onClick: () -> Void = {}
    private let label = NSTextField(labelWithString: Strings.downloadsFullHistory)
    private let glyph = NSImageView()
    private var hovering = false {
        didSet { if hovering != oldValue { applyColors() } }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        label.font = ChromeBubbleMetrics.mediumFont
        glyph.image = .icon(.browserToolbarOpennewtab, size: 20)
        addSubview(label)
        addSubview(glyph)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(Strings.downloadsFullHistory)
        setAccessibilityIdentifier("browser.downloads.fullHistory")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func accessibilityPerformPress() -> Bool {
        onClick()
        return true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    /// The press stays here, so the release comes back to this row.
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick() }
    }

    override func layout() {
        super.layout()
        let font = ChromeBubbleMetrics.mediumFont
        let height = ceil(label.intrinsicContentSize.height)
        let center = ChromeDownloadsBubbleView.Chrome.footerCenterY
        label.frame = CGRect(x: ChromeDownloadsBubbleView.Chrome.inset - 2, y: (center - font.capHeight / 2 - (font.ascender - font.capHeight)).rounded(),
                             width: bounds.width - 80, height: height)
        glyph.frame = CGRect(x: 289.75 - 10, y: center - 10, width: 20, height: 20)
    }

    func applyColors() {
        performWithTheme {
            let colors = ChromeBubbleColors.current
            label.textColor = colors.onSurface
            glyph.contentTintColor = colors.footerIcon
            layer?.backgroundColor = hovering ? colors.rowHover.cgColor : nil
        }
    }
}

/// One download: its file icon, name and status, the buttons for its state on hover, and a progress line while it
/// runs. A click opens the finished file, a drag carries it out as a file URL, a right-click shows the row's menu.
public final class ChromeDownloadRowView: NSView, NSDraggingSource {
    public let download: BrowserDownload
    private let actions: ChromeDownloadsBubbleView.Actions
    private let icon = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let statusLabel = NSTextField(labelWithString: "")
    private let progressTrack = CALayer()
    private let progressBar = CALayer()
    private var buttons: [ChromeImageButton] = []
    /// What each shown button runs (by its tag).
    private var buttonRuns: [() -> Void] = []
    /// The file-type icon, looked up once (its type does not change while the row shows).
    private lazy var fileIcon: NSImage = actions.icon(download)
    private var follow: ObservationLoop?
    private var downEvent: NSEvent?
    private var dragged = false
    public private(set) var hovering = false {
        didSet { if hovering != oldValue { render() } }
    }

    typealias Chrome = ChromeDownloadsBubbleView.Chrome

    init(download: BrowserDownload, actions: ChromeDownloadsBubbleView.Actions) {
        self.download = download
        self.actions = actions
        super.init(frame: .zero)
        wantsLayer = true
        icon.imageScaling = .scaleProportionallyUpOrDown
        nameLabel.font = ChromeBubbleMetrics.mediumFont
        nameLabel.lineBreakMode = .byTruncatingMiddle
        statusLabel.font = Typography.system(.default, size: Chrome.statusSize, weight: .regular)
        statusLabel.lineBreakMode = .byTruncatingTail
        for view in [icon, nameLabel, statusLabel] { addSubview(view) }
        for bar in [progressTrack, progressBar] {
            bar.cornerRadius = Chrome.progressHeight / 2 // radius-allow: Chrome's progress line has round ends
            layer?.addSublayer(bar)
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier("browser.downloads.row")
        // Follows the download (progress, end) while the row shows.
        follow = ObservationLoop { [weak self] in self?.render() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    public override var isFlipped: Bool { true }
    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    var preferredHeight: CGFloat { download.status == .inProgress ? Chrome.progressRowHeight : Chrome.rowHeight }

    /// The status line as it reads.
    public var statusText: String { statusLabel.stringValue }
    /// The buttons the row shows now (their accessibility identifiers).
    public var buttonIDs: [String] { buttons.filter { !$0.isHidden }.compactMap { $0.accessibilityIdentifier() } }

    private var failed: Bool {
        switch download.status {
        case .failed, .blocked: true
        case .inProgress, .finished, .cancelled: false
        }
    }

    /// The row's buttons for its state (Chrome's quick actions): Show in Finder and Open for a finished file; Pause
    /// or Resume and Cancel while it runs; Retry when it failed and its engine can start it again.
    private func wantedButtons() -> [(IconName, String, String, () -> Void)] {
        let labels = actions.labels
        switch download.status {
        case .finished:
            guard actions.file(download) != nil else { return [] }
            return [(.folder, labels.showInFinder, "browser.downloads.row.reveal", { [actions, download] in actions.reveal(download) }),
                    (.browserToolbarOpennewtab, labels.open, "browser.downloads.row.open", { [actions, download] in actions.open(download) })]
        case .inProgress:
            var list: [(IconName, String, String, () -> Void)] = []
            if download.canPause {
                list.append(download.isPaused
                    ? (.browserTabPlay, labels.resume, "browser.downloads.row.resume", { [actions, download] in actions.togglePause(download) })
                    : (.browserTabPause, labels.pause, "browser.downloads.row.pause", { [actions, download] in actions.togglePause(download) }))
            }
            list.append((.taskStatusCanceled, labels.cancel, "browser.downloads.row.cancel", { [actions, download] in actions.cancel(download) }))
            return list
        case .failed, .cancelled:
            guard download.canRetry else { return [] }
            return [(.browserToolbarReload, labels.retry, "browser.downloads.row.retry", { [actions, download] in actions.retry(download) })]
        case .blocked:
            return []
        }
    }

    private func render() {
        icon.image = failed ? .icon(.statusError, size: Chrome.iconSize, style: .solid) : fileIcon
        nameLabel.stringValue = download.filename
        statusLabel.stringValue = ChromeDownloadStatus.text(download, ended: actions.endedStatus)
        setAccessibilityLabel("\(download.filename), \(statusLabel.stringValue)")
        _ = download.fraction
        // The buttons follow the state (finished, running, paused, failed) and the hover, not every progress tick.
        let wanted = hovering ? wantedButtons() : []
        if wanted.map(\.2) != buttons.compactMap({ $0.accessibilityIdentifier() }) {
            buttons.forEach { $0.removeFromSuperview() }
            buttonRuns = wanted.map(\.3)
            buttons = wanted.enumerated().map { index, entry in
                let button = ChromeImageButton(icon: entry.0, size: Chrome.buttonIcon, label: entry.1, id: entry.2)
                button.ink = { ChromeBubbleColors.current.onSurfaceSubtle }
                button.tag = index
                button.target = self
                button.action = #selector(buttonClicked(_:))
                addSubview(button)
                return button
            }
        }
        needsLayout = true
        applyColors()
    }

    @objc private func buttonClicked(_ sender: NSButton) {
        guard buttonRuns.indices.contains(sender.tag) else { return }
        buttonRuns[sender.tag]()
    }

    public override func layout() {
        super.layout()
        icon.frame = CGRect(x: Chrome.iconLeading, y: Chrome.iconTop, width: Chrome.iconSize, height: Chrome.iconSize)
        let textRight = buttons.isEmpty ? bounds.width - Chrome.inset : Chrome.buttonCenters[2 - min(2, buttons.count)] - Chrome.buttonSize / 2 - 4
        for (label, capTop) in [(nameLabel, Chrome.nameCapTop), (statusLabel, Chrome.statusCapTop)] {
            let font = label.font ?? ChromeBubbleMetrics.font
            label.frame = CGRect(x: Chrome.textLeading - 2, y: capTop - (font.ascender - font.capHeight),
                                 width: max(0, textRight - Chrome.textLeading), height: ceil(label.intrinsicContentSize.height))
        }
        for (index, button) in buttons.reversed().enumerated() {
            let center = Chrome.buttonCenters[Chrome.buttonCenters.count - 1 - index]
            button.frame = CGRect(x: center - Chrome.buttonSize / 2, y: Chrome.buttonCenterY - Chrome.buttonSize / 2,
                                  width: Chrome.buttonSize, height: Chrome.buttonSize)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let running = download.status == .inProgress
        let track = CGRect(x: Chrome.inset, y: Chrome.progressTop, width: bounds.width - Chrome.inset * 2, height: Chrome.progressHeight)
        progressTrack.frame = track
        // An unknown size shows a short arc's worth of line (the toolbar ring does the same).
        let fraction = download.fraction ?? 0.2
        progressBar.frame = CGRect(x: track.minX, y: track.minY, width: max(Chrome.progressHeight, track.width * fraction),
                                   height: track.height)
        progressTrack.isHidden = !running
        progressBar.isHidden = !running
        CATransaction.commit()
    }

    func applyColors() {
        performWithTheme {
            let colors = ChromeBubbleColors.current
            nameLabel.textColor = colors.onSurface
            statusLabel.textColor = failed ? colors.error : colors.onSurfaceSubtle
            icon.contentTintColor = failed ? colors.error : nil
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer?.backgroundColor = hovering ? colors.rowHover.cgColor : nil
            progressTrack.backgroundColor = colors.progressTrack.cgColor
            progressBar.backgroundColor = colors.primary.cgColor
            CATransaction.commit()
            buttons.forEach { $0.applyColors() }
        }
    }

    // MARK: Pointer

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    public override func mouseEntered(with event: NSEvent) {
        hovering = true
        actions.pointerEntered()
    }

    public override func mouseExited(with event: NSEvent) { hovering = false }

    /// The row shows its buttons (a pointer on it; captures and tests).
    public func setHovering(_ hovering: Bool) { self.hovering = hovering }

    public override func mouseDown(with event: NSEvent) {
        downEvent = event
        dragged = false
    }

    public override func mouseDragged(with event: NSEvent) {
        guard !dragged, let down = downEvent else { return }
        let start = down.locationInWindow, now = event.locationInWindow
        guard hypot(now.x - start.x, now.y - start.y) >= 3, let file = actions.file(download) else { return }
        dragged = true
        let item = NSDraggingItem(pasteboardWriter: file as NSURL)
        let image = NSWorkspace.shared.icon(forFile: file.path(percentEncoded: false))
        image.size = NSSize(width: 32, height: 32)
        let point = convert(down.locationInWindow, from: nil)
        item.setDraggingFrame(NSRect(x: point.x - 16, y: point.y - 16, width: 32, height: 32), contents: image)
        beginDraggingSession(with: [item], event: down, source: self)
    }

    public override func mouseUp(with event: NSEvent) {
        defer { downEvent = nil }
        guard !dragged, bounds.contains(convert(event.locationInWindow, from: nil)), actions.file(download) != nil else { return }
        actions.open(download)
    }

    public override func rightMouseDown(with event: NSEvent) {
        guard let menu = actions.menu(download)?.themeRows(in: themeScope.fullStrength) else { return super.rightMouseDown(with: event) }
        NSMenu.popUpContextMenu(menu.withoutSystemItems(), with: event, for: self)
    }

    public func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? [.copy, .generic] : [.copy, .generic, .link]
    }
}

/// A download's status line in Chrome's words: "19.5 KB • Done", "↓ 2.2/200 MB • 15 minutes left", "↓ 2.2/200 MB •
/// Paused"; a download that ended without its file reads the App's line (`ended`).
public enum ChromeDownloadStatus {
    /// "15 minutes": the largest unit only, spelled out (Chrome's ui::TimeFormat::Simple, FORMAT_REMAINING).
    @MainActor private static let timeLeft: DateComponentsFormatter = {
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .full
        formatter.maximumUnitCount = 1
        return formatter
    }()

    public static func text(_ download: BrowserDownload, ended: (BrowserDownload) -> String) -> String {
        // Chrome's sizes are binary (ui::FormatBytes: 19968 bytes read "19.5 KB").
        let size = { (bytes: Int64) in ByteCountFormatter.string(fromByteCount: bytes, countStyle: .binary) }
        switch download.status {
        case .finished:
            return "\(size(download.totalBytes ?? download.receivedBytes)) • \(Strings.downloadsDone)"
        case .inProgress:
            var amount = size(download.receivedBytes)
            if let total = download.totalBytes {
                let whole = size(total)
                // "2.2/200 MB": the received count without the unit when both read in the same unit.
                let unit = whole.split(separator: " ").last.map(String.init) ?? ""
                let received = amount.hasSuffix(" " + unit) ? String(amount.dropLast(unit.count + 1)) : amount
                amount = "\(received)/\(whole)"
            }
            if download.isPaused { return "↓ \(amount) • \(ended(download))" }
            guard let speed = download.bytesPerSecond, speed > 0, let total = download.totalBytes, total > download.receivedBytes else {
                return "↓ \(amount)"
            }
            let left = timeLeft.string(from: TimeInterval(total - download.receivedBytes) / TimeInterval(speed)) ?? ""
            return "↓ \(amount) • \(Strings.downloadsTimeLeft(left))"
        case .failed, .cancelled, .blocked:
            return ended(download)
        }
    }
}
