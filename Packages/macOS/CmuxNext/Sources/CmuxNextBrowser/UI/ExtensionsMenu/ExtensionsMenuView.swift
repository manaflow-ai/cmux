import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// The Extensions bubble's content: Google Chrome 156's Extensions menu on macOS (the legacy
/// `ExtensionsMenuView`, `extensions_menu_view.cc`, as measured on real Chrome 156): the title
/// "Extensions" and a close button; the extensions in Chrome's sections by their access to the site
/// ("Full access", "Access requested", "No access needed"), each section with its header and Chrome's
/// line under it and its rows by name; the list scrolls above ``ExtensionsMenuStyle/maxListHeight``;
/// then a separator and "Manage Extensions". With no extensions it says so and offers the store
/// (cmux's: Chrome has no empty menu).
///
/// Rows are kept by extension id and reused: an open shows the rows it already has and changes
/// only the ones whose extension changed.
final class ExtensionsMenuView: NSView {
    /// Callbacks of the bubble's controls.
    struct Actions {
        var run: (String) -> Void = { _ in }
        var pin: (String, Bool) -> Void = { _, _ in }
        var more: (String, NSView) -> Void = { _, _ in }
        var manage: () -> Void = {}
        var webStore: () -> Void = {}
        var close: () -> Void = {}
    }

    /// One listed extension and what the row shows of it.
    struct Entry {
        var info: BrowserExtensionInfo
        var icon: NSImage
        var access: ExtensionSiteAccess
        var canPin: Bool
        var tooltip: String?
    }

    var actions = Actions()
    private let style: ExtensionsMenuStyle
    private let titleLabel = ThemedLabel(labelWithString: "")
    let closeButton: ExtensionsMenuHoverButton
    private let scrollView = OverlayScrollView()
    private let list = ExtensionsMenuListView()
    private var sectionViews: [ExtensionSiteAccess.Group: ExtensionsMenuSectionHeader] = [:]
    private let empty: ExtensionsMenuEmptyView
    private let footerSeparator = ExtensionsMenuSeparator()
    let manageButton: ExtensionsMenuHoverButton
    /// "Get Extensions" (the Chrome Web Store): shown only with no extensions installed.
    let webStoreButton: ExtensionsMenuHoverButton
    private(set) var rows: [ExtensionsMenuItemView] = []
    private var rowsByID: [String: ExtensionsMenuItemView] = [:]
    /// The list's sections in order, each with its rows.
    private var sections: [(ExtensionSiteAccess.Group, [ExtensionsMenuItemView])] = []
    /// Rows whose manifest was not read, after the sections and without a title.
    private var ungrouped: [ExtensionsMenuItemView] = []
    private var listHeight: CGFloat = 0

    init(style: ExtensionsMenuStyle = .standard) {
        self.style = style
        let closeBorder = (style.closeButton - style.buttonIcon) / 2
        closeButton = ExtensionsMenuHoverButton(
            image: NSImage.icon(.browserToolbarClose, size: style.buttonIcon), imageSize: style.buttonIcon, imageBox: style.buttonIcon,
            insets: NSEdgeInsets(top: closeBorder, left: closeBorder, bottom: closeBorder, right: closeBorder), style: style
        )
        closeButton.circularHighlight = true
        // The footer's glyph sits in the extension icons' column, its label in their names' column.
        let glyphLeading = style.iconCenter - style.buttonIcon / 2
        let footerInsets = NSEdgeInsets(top: 0, left: glyphLeading, bottom: 0, right: 8)
        let footerSpacing = style.labelLeading - glyphLeading - style.buttonIcon
        manageButton = ExtensionsMenuHoverButton(
            image: NSImage.icon(.browserExtensionsManage, size: style.buttonIcon), imageSize: style.buttonIcon,
            imageBox: style.buttonIcon, title: Strings.extensionMenuTitle(.manage), insets: footerInsets,
            imageLabelSpacing: footerSpacing, style: style
        )
        webStoreButton = ExtensionsMenuHoverButton(
            image: NSImage.icon(.browserExtensionsWebstore, size: style.buttonIcon), imageSize: style.buttonIcon,
            imageBox: style.buttonIcon, title: Strings.extensionMenuGetExtensions, insets: footerInsets,
            imageLabelSpacing: footerSpacing, style: style
        )
        empty = ExtensionsMenuEmptyView(style: style)
        super.init(frame: NSRect(x: 0, y: 0, width: style.width, height: 100))
        titleLabel.stringValue = Strings.extensions
        titleLabel.font = style.titleFont
        titleLabel.themeColor = { ExtensionsMenuStyle.text }
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setAccessibilityRole(.staticText)
        closeButton.setAccessibilityLabel(Strings.extensionMenuClose)
        closeButton.themedToolTip = Strings.extensionMenuClose
        closeButton.setAccessibilityIdentifier("\(ExtensionsMenu.menuIdentifier).close")
        closeButton.onPress = { [weak self] in self?.actions.close() }
        manageButton.setAccessibilityIdentifier(ExtensionsMenu.footerIdentifier(.manage))
        manageButton.onPress = { [weak self] in self?.actions.manage() }
        webStoreButton.setAccessibilityIdentifier(ExtensionsMenu.footerIdentifier(.webStore))
        webStoreButton.onPress = { [weak self] in self?.actions.webStore() }
        for group in ExtensionSiteAccess.Group.allCases {
            sectionViews[group] = ExtensionsMenuSectionHeader(title: Strings.extensionSection(group),
                                                              detail: Strings.extensionSectionDetail(group), style: style)
        }
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.verticalScrollElasticity = .none
        scrollView.documentView = list
        SystemScrollers.follow(scrollView)
        for view in [titleLabel, closeButton, scrollView, empty, footerSeparator, manageButton, webStoreButton] as [NSView] {
            addSubview(view)
        }
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    /// Shows `entries` in Chrome's sections by their access, each section by name (case-insensitive, as
    /// Chrome sorts). A row for an extension shown before is reused and updated in place; rows of
    /// extensions no longer listed go.
    func update(_ entries: [Entry]) {
        var byID: [String: ExtensionsMenuItemView] = [:]
        var grouped: [ExtensionSiteAccess.Group: [ExtensionsMenuItemView]] = [:]
        var ungrouped: [ExtensionsMenuItemView] = []
        let sorted = entries.enumerated().sorted { lhs, rhs in
            let order = lhs.element.info.name.localizedCaseInsensitiveCompare(rhs.element.info.name)
            return order == .orderedSame ? lhs.offset < rhs.offset : order == .orderedAscending
        }.map(\.element)
        for entry in sorted {
            let info = entry.info
            let row: ExtensionsMenuItemView
            if let existing = rowsByID[info.id] {
                if existing.info != info || existing.access != entry.access || existing.canPin != entry.canPin {
                    existing.apply(info, icon: entry.icon, access: entry.access, canPin: entry.canPin)
                }
                row = existing
            } else {
                row = makeRow(entry)
            }
            row.primary.themedToolTip = entry.tooltip
            byID[info.id] = row
            if let group = entry.access.group { grouped[group, default: []].append(row) } else { ungrouped.append(row) }
        }
        for row in rows where byID[row.extensionID] == nil { row.removeFromSuperview() }
        sections = ExtensionSiteAccess.Group.allCases.compactMap { group in grouped[group].map { (group, $0) } }
        self.ungrouped = ungrouped
        rows = sections.flatMap(\.1) + ungrouped
        rowsByID = byID
        for row in rows where row.superview !== list { list.addSubview(row) }
        for (group, header) in sectionViews {
            let shown = grouped[group] != nil
            if shown, header.superview !== list { list.addSubview(header) }
            if !shown { header.removeFromSuperview() }
        }
        let textWidth = style.width - style.inset * 2
        empty.isHidden = !entries.isEmpty
        scrollView.isHidden = entries.isEmpty
        webStoreButton.isHidden = !entries.isEmpty
        listHeight = sections.reduce(CGFloat(0)) { height, section in
            height + (sectionViews[section.0]?.height(width: textWidth) ?? 0) + CGFloat(section.1.count) * style.rowHeight
        } + CGFloat(ungrouped.count) * style.rowHeight
        setFrameSize(NSSize(width: style.width, height: style.headerHeight + visibleListHeight + 1 + footerHeight))
        needsLayout = true
    }

    private var footerRows: Int { webStoreButton.isHidden ? 1 : 2 }
    private var footerHeight: CGFloat { CGFloat(footerRows) * style.rowHeight }
    private var visibleListHeight: CGFloat { rows.isEmpty ? style.emptyHeight : min(listHeight, style.maxListHeight) }

    private func makeRow(_ entry: Entry) -> ExtensionsMenuItemView {
        let row = ExtensionsMenuItemView(info: entry.info, icon: entry.icon, access: entry.access, canPin: entry.canPin, style: style)
        let id = entry.info.id
        row.onRun = { [weak self] in self?.actions.run(id) }
        row.onPin = { [weak self] pinned in self?.actions.pin(id, pinned) }
        row.onMore = { [weak self, weak row] in
            guard let self, let row else { return }
            actions.more(id, row.moreButton)
        }
        return row
    }

    /// The row of extension `id`, when listed.
    func row(for id: String) -> ExtensionsMenuItemView? { rowsByID[id] }

    /// The titled sections shown, in order, each with its rows.
    var shownSections: [(ExtensionSiteAccess.Group, [ExtensionsMenuItemView])] { sections }

    /// The keyboard order: the rows' buttons, the footer, then the close button (Chrome's arrow
    /// keys walk the bubble's focus chain).
    var focusOrder: [NSView] {
        rows.flatMap(\.focusableButtons) + [manageButton] + (webStoreButton.isHidden ? [] : [webStoreButton]) + [closeButton]
    }

    override func layout() {
        super.layout()
        let width = bounds.width
        let inset = style.inset
        // Header: the title on Chrome's baseline, the close button at Chrome's center.
        let side = style.closeButton
        closeButton.frame = NSRect(x: width - style.closeCenterFromRight - side / 2, y: style.closeCenterY - side / 2,
                                   width: side, height: side)
        let font = style.titleFont
        let titleHeight = ceil(font.ascender - font.descender)
        titleLabel.frame = titleLabel.frame(forAlignmentRect: NSRect(x: inset, y: style.titleBaseline - font.ascender,
                                                                     width: max(0, closeButton.frame.minX - inset - 8), height: titleHeight))

        // The list (or the empty state in its place), right under the header.
        let listTop = style.headerHeight
        let visible = visibleListHeight
        scrollView.frame = NSRect(x: 0, y: listTop, width: width, height: visible)
        empty.frame = NSRect(x: 0, y: listTop, width: width, height: visible)
        list.frame = NSRect(x: 0, y: 0, width: width, height: listHeight)
        let rowWidth = width - inset * 2
        var y: CGFloat = 0
        for (group, rows) in sections {
            if let header = sectionViews[group] {
                let height = header.height(width: rowWidth)
                header.frame = NSRect(x: inset, y: y, width: rowWidth, height: height)
                y += height
            }
            for row in rows {
                row.frame = NSRect(x: inset, y: y, width: rowWidth, height: style.rowHeight)
                y += style.rowHeight
            }
        }
        for row in ungrouped {
            row.frame = NSRect(x: inset, y: y, width: rowWidth, height: style.rowHeight)
            y += style.rowHeight
        }

        // Footer: a full-width separator, then Manage Extensions (and Get Extensions with none installed).
        footerSeparator.frame = NSRect(x: 0, y: listTop + visible, width: width, height: 1)
        manageButton.frame = NSRect(x: inset, y: footerSeparator.frame.maxY, width: rowWidth, height: style.rowHeight)
        webStoreButton.frame = NSRect(x: inset, y: manageButton.frame.maxY, width: rowWidth, height: style.rowHeight)
    }

    /// Scrolls the list so `view` (a row's button) shows: the keyboard moved onto it.
    func reveal(_ view: NSView) {
        guard view.isDescendant(of: list) else { return }
        list.scrollToVisible(view.convert(view.bounds, to: list))
    }
}

/// A flipped plain view: the list grows downward from its top.
private final class ExtensionsMenuListView: NSView {
    override var isFlipped: Bool { true }
}

/// A section's header (Chrome: an emphasized short title, then the longer explanation under it, both
/// `CONTEXT_DIALOG_BODY_TEXT_SMALL`, 13 points on 20 point lines), with `DISTANCE_CONTROL_LIST_VERTICAL`
/// above it.
private final class ExtensionsMenuSectionHeader: NSView {
    private let title = ThemedLabel(labelWithString: "")
    private let detail = ThemedLabel(wrappingLabelWithString: "")
    private let titleText: String
    private let detailText: String
    private let style: ExtensionsMenuStyle

    init(title text: String, detail detailText: String, style: ExtensionsMenuStyle) {
        self.style = style
        titleText = text
        self.detailText = detailText
        super.init(frame: .zero)
        title.lineBreakMode = .byTruncatingTail
        title.themeColor = { ExtensionsMenuStyle.text }
        title.setAccessibilityRole(.staticText)
        detail.themeColor = { ExtensionsMenuStyle.text }
        detail.setAccessibilityRole(.staticText)
        applyText()
        addSubview(title)
        addSubview(detail)
    }

    /// The two texts in the scope's ink (the attributed strings carry their color, so a theme change sets them again).
    private func applyText() {
        performWithTheme {
            let color = ExtensionsMenuStyle.text
            title.attributedStringValue = Self.lines(titleText, font: style.sectionFont, lineHeight: style.lineHeight, color: color)
            detail.attributedStringValue = Self.lines(detailText, font: style.descriptionFont, lineHeight: style.lineHeight, color: color)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyText()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyText()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    /// `text` on fixed lines of `lineHeight`, each glyph line centered in its line (a label puts a taller
    /// line's extra space below the glyphs; the negative baseline offset moves half of it above, so the caps
    /// sit where Chrome's do: measured 5 points lower than without it, capture 7e47970c vs reference).
    private static func lines(_ text: String, font: NSFont, lineHeight: CGFloat, color: NSColor) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = lineHeight
        paragraph.maximumLineHeight = lineHeight
        paragraph.lineBreakMode = .byWordWrapping
        let natural = font.ascender - font.descender
        return NSAttributedString(string: text, attributes: [
            .font: font, .foregroundColor: color, .paragraphStyle: paragraph, .baselineOffset: -(lineHeight - natural) / 2,
        ])
    }

    private func detailHeight(width: CGFloat) -> CGFloat {
        detail.preferredMaxLayoutWidth = width
        let natural = detail.intrinsicContentSize.height
        return max(style.lineHeight, (natural / style.lineHeight).rounded() * style.lineHeight)
    }

    /// The header's height at `width`: the padding, the title line, the explanation's lines and the space
    /// before the first row.
    func height(width: CGFloat) -> CGFloat {
        style.sectionTopPadding + style.lineHeight + detailHeight(width: width) + style.sectionBottomPadding
    }

    override func layout() {
        super.layout()
        let width = bounds.width
        title.frame = title.frame(forAlignmentRect: NSRect(x: 0, y: style.sectionTopPadding, width: width, height: style.lineHeight))
        detail.frame = detail.frame(forAlignmentRect: NSRect(x: 0, y: style.sectionTopPadding + style.lineHeight, width: width,
                                                             height: detailHeight(width: width)))
    }
}

/// The bubble with no extensions: Chrome's puzzle piece, "No extensions installed", and where to
/// find some (the footer's Get Extensions).
private final class ExtensionsMenuEmptyView: NSView {
    private let icon = ThemedImageView()
    private let title = ThemedLabel(labelWithString: Strings.noExtensions)
    private let detail = ThemedLabel(wrappingLabelWithString: Strings.extensionMenuEmptyDetail)
    private let style: ExtensionsMenuStyle

    init(style: ExtensionsMenuStyle) {
        self.style = style
        super.init(frame: .zero)
        icon.image = NSImage.icon(.browserToolbarExtensions, size: 28)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.themeTint = { ExtensionsMenuStyle.icon }
        title.font = style.sectionFont
        title.themeColor = { ExtensionsMenuStyle.text }
        title.alignment = .center
        detail.font = style.descriptionFont
        detail.themeColor = { ExtensionsMenuStyle.text }
        detail.alignment = .center
        for view in [icon, title, detail] { addSubview(view) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        let width = bounds.width - style.inset * 2
        let titleHeight = ceil(title.intrinsicContentSize.height)
        detail.preferredMaxLayoutWidth = width
        let detailHeight = ceil(detail.intrinsicContentSize.height)
        let iconSide: CGFloat = 28
        let total = iconSide + 10 + titleHeight + 2 + detailHeight
        var y = (bounds.height - total) / 2
        icon.frame = NSRect(x: (bounds.width - iconSide) / 2, y: y, width: iconSide, height: iconSide)
        y += iconSide + 10
        title.frame = NSRect(x: style.inset, y: y, width: width, height: titleHeight)
        y += titleHeight + 2
        detail.frame = NSRect(x: style.inset, y: y, width: width, height: detailHeight)
    }
}

/// A one-point line in Chrome's separator color (`views::Separator`, `kColorSeparator`).
private final class ExtensionsMenuSeparator: NSView {
    override func draw(_ dirtyRect: NSRect) {
        performWithTheme {
            ExtensionsMenuStyle.separator.setFill()
            bounds.fill()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}
