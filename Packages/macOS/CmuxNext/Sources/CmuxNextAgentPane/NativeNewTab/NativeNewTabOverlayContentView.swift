import AppKit
import CmuxNextCompat
import CmuxNextDesign
import CmuxNextIcons

/// Thin AppKit presentation content hosted inside ``NativeNewTabOverlayController``'s shared glass
/// panel: one search header (pack icon + `NSTextField` + compact `Terminal | Browser | Agent`
/// switch), a hairline divider, and 9 pooled ``NativeNewTabRowView``s driven by Rust-ranked
/// ``NativeNewTabModel`` rows.
@MainActor
final class NativeNewTabOverlayContentView: NSView, NSTextFieldDelegate {
    static let headerHeight: CGFloat = 46
    static let poolSize = 9

    var onPreferredHeightChange: ((CGFloat) -> Void)?

    private weak var model: NativeNewTabModel?
    private let strings = NativeNewTabStrings()
    private let glassIcon = NSImageView()
    private let field = NSTextField()
    private let kinds = NSSegmentedControl()
    private let divider = NSBox()
    private var rowViews: [NativeNewTabRowView] = []
    private var shownRows: [NativeNewTabRow] = []
    private let faviconImages = NSCache<NSString, NSImage>()
    private var following: Task<Void, Never>?
    private var followingFavicons: Task<Void, Never>?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        build()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func build() {
        glassIcon.image = NSImage.icon(symbol: "magnifyingglass", size: Metrics.iconSize)
        glassIcon.contentTintColor = .secondaryLabelColor
        glassIcon.imageScaling = .scaleProportionallyDown

        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.placeholderString = strings.placeholder
        field.font = Typography.search
        field.lineBreakMode = .byTruncatingTail
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.delegate = self
        field.setAccessibilityIdentifier("cmux.newTabOverlay.field")

        kinds.controlSize = .small
        kinds.segmentStyle = .automatic
        kinds.trackingMode = .selectOne
        kinds.segmentCount = AgentPaneTabKind.allCases.count
        for (index, kind) in AgentPaneTabKind.allCases.enumerated() {
            kinds.setLabel(strings.title(kind), forSegment: index)
        }
        kinds.target = self
        kinds.action = #selector(kindChanged)
        kinds.setAccessibilityIdentifier("cmux.newTabOverlay.kind")

        divider.boxType = .separator
        divider.isHidden = true

        for view in [glassIcon, field, kinds, divider] as [NSView] { addSubview(view) }
        // Pre-allocate the 9 pooled row views once at warm-up so keystrokes allocate zero NSViews.
        for _ in 0..<Self.poolSize {
            let row = NativeNewTabRowView(frame: .zero)
            row.isHidden = true
            rowViews.append(row)
            addSubview(row)
        }
    }

    func bind(_ model: NativeNewTabModel) {
        unbind()
        self.model = model
        render()
        following = Task { [weak self, weak model] in
            guard let model else { return }
            for await _ in ObservationStream({ _ = model.page; _ = model.text; _ = model.kind; _ = model.highlighted; _ = model.chats }) {
                guard let self, !Task.isCancelled else { return }
                self.render()
            }
        }
        followingFavicons = Task { [weak self, weak model] in
            guard let model else { return }
            for await _ in ObservationStream({ _ = model.faviconRevisionTick() }) {
                guard let self, !Task.isCancelled else { return }
                model.refreshFaviconPage()
                self.render()
            }
        }
    }

    func unbind() {
        following?.cancel()
        followingFavicons?.cancel()
        following = nil
        followingFavicons = nil
        model = nil
        shownRows = []
        for view in rowViews {
            view.isHidden = true
            view.activate = { _ in }
            view.frame = .zero
        }
        divider.isHidden = true
    }

    func focusField() {
        window?.makeFirstResponder(field)
        if let editor = field.currentEditor() as? NSTextView {
            editor.isContinuousSpellCheckingEnabled = false
            editor.isGrammarCheckingEnabled = false
            editor.isAutomaticSpellingCorrectionEnabled = false
            editor.isAutomaticTextReplacementEnabled = false
            editor.isAutomaticQuoteSubstitutionEnabled = false
            editor.isAutomaticDashSubstitutionEnabled = false
            editor.isAutomaticTextCompletionEnabled = false
            editor.isAutomaticDataDetectionEnabled = false
            editor.isAutomaticLinkDetectionEnabled = false
            let length = field.stringValue.utf16.count
            editor.selectedRange = NSRange(location: length, length: 0)
        }
    }

    func preferredCardSize(maxWidth: CGFloat) -> CGSize {
        let width = min(NativeNewTabOverlayController.cardWidth, max(360, maxWidth - 32))
        return CGSize(width: width, height: preferredCardHeight)
    }

    private var preferredCardHeight: CGFloat {
        let count = shownRows.count
        guard count > 0 else { return Self.headerHeight }
        return Self.headerHeight + 1 + 2 * Metrics.space2 + CGFloat(count) * NativeNewTabRowView.height
    }

    func render() {
        guard let model else { return }
        let result = model.queryResult()
        if let index = AgentPaneTabKind.allCases.firstIndex(of: result.resolvedKind), kinds.selectedSegment != index {
            kinds.selectedSegment = index
        }
        if field.stringValue != model.text { field.stringValue = model.text }
        let font = Typography.search
        if field.font != font { field.font = font }

        let rows = result.rows
        let selected = rows.isEmpty ? nil : min(model.highlighted ?? 0, rows.count - 1)
        while rowViews.count < rows.count {
            let row = NativeNewTabRowView(frame: .zero)
            rowViews.append(row)
            addSubview(row)
        }
        for (index, view) in rowViews.enumerated() {
            guard index < rows.count else {
                view.isHidden = true
                view.activate = { _ in }
                view.frame = .zero
                continue
            }
            let row = rows[index]
            view.isHidden = false
            view.show(NativeNewTabRowContent(row, strings: strings, home: model.page.home),
                      selected: index == selected, images: faviconImages)
            view.activate = { [weak model] event in model?.activate(row, event: event) }
        }
        divider.isHidden = rows.isEmpty
        if rows != shownRows {
            let previousHeight = preferredCardHeight
            shownRows = rows
            needsLayout = true
            let nextHeight = preferredCardHeight
            if abs(nextHeight - previousHeight) > 0.5 {
                onPreferredHeightChange?(nextHeight)
            }
        }
    }

    @objc private func kindChanged() {
        guard let model else { return }
        let all = AgentPaneTabKind.allCases
        guard all.indices.contains(kinds.selectedSegment) else { return }
        model.kind = all[kinds.selectedSegment]
        render()
        focusField()
    }

    func controlTextDidChange(_ notification: Notification) {
        guard let model else { return }
        model.text = field.stringValue
        render()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard let model else { return false }
        switch selector {
        case #selector(NSResponder.moveDown(_:)):
            model.move(1)
        case #selector(NSResponder.moveUp(_:)):
            model.move(-1)
        case #selector(NSResponder.insertNewline(_:)):
            model.commit(event: NSApp?.currentEvent.flatMap { $0.type == .keyDown ? $0 : nil })
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            model.dismiss()
            return true
        default:
            return false
        }
        render()
        return true
    }

    override func layout() {
        super.layout()
        let width = bounds.width
        let inset = Metrics.space4
        var y = bounds.height - Self.headerHeight

        glassIcon.frame = NSRect(x: inset, y: y + floor((Self.headerHeight - 16) / 2), width: 16, height: 16)

        let switchSize = kinds.intrinsicContentSize
        let switchX = max(inset, width - inset - switchSize.width)
        kinds.frame = NSRect(x: switchX, y: y + floor((Self.headerHeight - switchSize.height) / 2),
                             width: switchSize.width, height: switchSize.height)

        let fieldX = glassIcon.frame.maxX + Metrics.space3
        let fieldHeight = ceil(field.intrinsicContentSize.height)
        let fieldWidth = max(0, switchX - Metrics.space3 - fieldX)
        field.frame = NSRect(x: fieldX, y: y + floor((Self.headerHeight - fieldHeight) / 2),
                             width: fieldWidth, height: fieldHeight)

        guard !shownRows.isEmpty else { return }
        y -= 1
        divider.frame = NSRect(x: 0, y: y, width: width, height: 1)
        y -= Metrics.space2
        for index in 0..<shownRows.count {
            y -= NativeNewTabRowView.height
            rowViews[index].frame = NSRect(x: 0, y: y, width: width, height: NativeNewTabRowView.height)
        }
    }
}
