import AppKit
import CmuxNextDesign

/// What the person picks a page's screen share from, in the prompt bar (`BrowserPromptKind.screenShareSources`):
/// the Screen Sharing helper's displays and windows as one pop-up menu (``ScreenShareDesign/Picker/menu``) or as
/// rows with one selected (``ScreenShareDesign/Picker/list``). The main display is selected first.
final class ScreenSharePickerView: NSView {
    /// The picked source's id.
    private(set) var selectedID: String?
    /// A row's double click: share it now.
    var onChoose: (() -> Void)?

    private let popUp = ThemedPopUpButton(frame: .zero, pullsDown: false)
    private let scroll = NSScrollView()
    private let rows = ScreenShareSourceRows()
    private var scrollHeight: NSLayoutConstraint?
    private let density = DensityBinding()
    /// The list shows this many rows before it scrolls; the half row says there is more.
    private static let visibleRows: CGFloat = 5.5

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        popUp.translatesAutoresizingMaskIntoConstraints = false
        popUp.target = self
        popUp.action = #selector(menuPicked)
        rows.orientation = .vertical
        rows.alignment = .leading
        rows.spacing = 0
        rows.translatesAutoresizingMaskIntoConstraints = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.autohidesScrollers = true
        scroll.documentView = rows
        addSubview(popUp)
        addSubview(scroll)
        let height = scroll.heightAnchor.constraint(equalToConstant: 0)
        scrollHeight = height
        NSLayoutConstraint.activate([
            popUp.leadingAnchor.constraint(equalTo: leadingAnchor),
            popUp.trailingAnchor.constraint(equalTo: trailingAnchor),
            popUp.topAnchor.constraint(equalTo: topAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor),
            // The rows start at the top of the list (a flipped document pinned to the clip view's top), so the main
            // display shows selected and the half row at the bottom says there is more.
            rows.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            rows.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            rows.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            height,
        ])
        density.update { [weak self] in
            self?.popUp.font = BrowserMetrics.bodyFont
            self?.invalidateIntrinsicContentSize()
        }
        density.start()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private var style = ScreenShareDesign.Picker.menu

    override var intrinsicContentSize: NSSize {
        let height = style == .menu ? popUp.intrinsicContentSize.height : scrollHeight?.constant ?? 0
        return NSSize(width: NSView.noIntrinsicMetric, height: height)
    }

    func show(_ sources: [BrowserCaptureSource], style: ScreenShareDesign.Picker) {
        self.style = style
        let names = ScreenShareSourceNames(sources)
        selectedID = sources.first?.id
        popUp.isHidden = style != .menu
        scroll.isHidden = style != .list
        popUp.removeAllItems()
        rows.arrangedSubviews.forEach { $0.removeFromSuperview() }
        switch style {
        case .menu:
            var previous: BrowserCaptureSource.Kind?
            for source in sources {
                // The displays, a line, the windows.
                if source.kind == .window, previous == .display { popUp.menu?.addItem(.separator()) }
                previous = source.kind
                let item = NSMenuItem(title: names.menuTitle(of: source), action: nil, keyEquivalent: "")
                item.representedObject = source.id
                popUp.menu?.addItem(item)
            }
            popUp.selectItem(at: 0)
        case .list:
            for source in sources {
                let row = ScreenShareSourceRow(title: names.title(of: source), detail: names.detail(of: source))
                row.id = source.id
                row.target = self
                row.action = #selector(rowPicked(_:))
                rows.addArrangedSubview(row)
                row.widthAnchor.constraint(equalTo: rows.widthAnchor).isActive = true
            }
            let rowHeight = BrowserMetrics.controlHeight
            scrollHeight?.constant = rowHeight * min(CGFloat(sources.count), Self.visibleRows)
            scroll.hasVerticalScroller = CGFloat(sources.count) > Self.visibleRows
            updateRows()
        }
        invalidateIntrinsicContentSize()
    }

    @objc private func menuPicked() {
        selectedID = popUp.selectedItem?.representedObject as? String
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

/// One display or window of the list picker: its name, its size, the selection fill when picked.
final class ScreenShareSourceRow: ClickableButton {
    var id = ""
    var isSelected = false { didSet { updateLook() } }
    private let titleLabel = ChromeLabel(labelWithString: "")
    private let detailLabel = ChromeLabel(labelWithString: "")
    private var hover: PointerHover?

    init(title: String, detail: String) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        self.title = ""
        wantsLayer = true
        titleLabel.stringValue = title
        titleLabel.lineBreakMode = .byTruncatingTail
        detailLabel.stringValue = detail
        for label in [titleLabel, detailLabel] {
            label.translatesAutoresizingMaskIntoConstraints = false
            addSubview(label)
        }
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detailLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        let inset = BrowserMetrics.itemSpacing
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: BrowserMetrics.controlHeight),
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            detailLabel.leadingAnchor.constraint(greaterThanOrEqualTo: titleLabel.trailingAnchor, constant: inset),
            detailLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset),
            detailLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel(detail.isEmpty ? title : "\(title), \(detail)")
        hover = PointerHover(self) { [weak self] _ in self?.updateLook() }
        updateLook()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateLook()
    }

    private func updateLook() {
        performWithTheme {
            titleLabel.font = isSelected ? BrowserMetrics.emphasizedFont : BrowserMetrics.bodyFont
            detailLabel.font = BrowserMetrics.captionFont
            titleLabel.textColor = Palette.textPrimary
            detailLabel.textColor = Palette.textSecondary
            let fill = isSelected ? Palette.selectionFill : (hover?.isHovering ?? false) ? Palette.hoverFill : .clear
            layer?.backgroundColor = fill.cgColor
            layer?.cornerRadius = Metrics.buttonCornerRadius
        }
        setAccessibilityValue(isSelected)
    }
}

/// How the picker names the helper's sources: one display is the Entire Screen; several are numbered, main
/// first; a window is its title. The name is also the label Chromium gives the page's track.
struct ScreenShareSourceNames {
    private var numbers: [String: Int] = [:]

    init(_ sources: [BrowserCaptureSource]) {
        let displays = sources.filter { $0.kind == .display }
        if displays.count > 1 {
            for (index, display) in displays.enumerated() { numbers[display.id] = index + 1 }
        }
    }

    func title(of source: BrowserCaptureSource) -> String {
        switch source.kind {
        case .window: source.title
        case .display:
            numbers[source.id].map { source.isMain ? Strings.screenShareMainScreen($0) : Strings.screenShareScreen($0) }
                ?? Strings.screenShareEntireScreen
        }
    }

    /// A display's size; nothing for a window.
    func detail(of source: BrowserCaptureSource) -> String {
        source.kind == .display && source.width > 0 ? Strings.screenShareSize(width: source.width, height: source.height) : ""
    }

    func menuTitle(of source: BrowserCaptureSource) -> String {
        let detail = detail(of: source)
        return detail.isEmpty ? title(of: source) : Strings.screenShareMenuItem(title(of: source), detail: detail)
    }

    func label(of source: BrowserCaptureSource) -> String { title(of: source) }
}
