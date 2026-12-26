#if os(iOS)
import CmuxMobileDesign
import CmuxMobileMarkdown
import UIKit
import UniformTypeIdentifiers

/// What a native row's views do with the person's input (links, copy and share of the
/// whole message, showing a long code card in full). A hold on an agent's text selects it in
/// place (Aziz, 2026-12-03); a hold on the person's own message opens its menu, whose Select
/// Text selects it in place (Aziz, 2026-12-10).
@MainActor
struct ChatNativeActions {
    var openLink: (URL) -> Void = { _ in }
    /// The whole message the block belongs to (nil for the session line).
    var message: (() -> String)?
    var showAll: () -> Void = {}
    /// A tap region's action (disclosures, diffs, the action row).
    var hit: (ChatNativeLayout.Hit) -> Void = { _ in }
    /// The rows the edit menu shows after Copy, Look Up and Share when a hold selects the row's
    /// text (a prompt's Edit and Resend, a tool's files), given the file id of the edit card held
    /// (a multi-file snippet).
    var selectionMenu: ((_ pressedFile: String?) -> [UIMenuElement])?
    /// The action row's "More" menu.
    var moreMenu: (() -> UIMenu)?
    /// The person's own message: a hold on its bubble opens this menu (the bubble lifts as its
    /// preview) in place of selecting text, given the row's Select Text to offer. Aziz, 2026-12-10:
    /// "agent messages are select text by default, while user sent messages are context menu as
    /// default with select text as an option".
    var contextMenu: ((_ selectText: @escaping () -> Void) -> UIMenu)?
    /// The files the edited-files card shows as viewed (by index).
    var viewed: Set<Int> = []
}

/// A transcript row drawn by UIKit from a `ChatNativeLayout` laid out off the main thread:
/// it never sizes itself (its height came with the layout) and reuses its views.
@MainActor
final class ChatNativeRowCell: UICollectionViewCell {
    /// None of its elements while the chat is out of sight (set by its list, `ChatTranscriptList.outOfSight`):
    /// on the tab grid the open chat's page is drawn scaled in its card, and its rows' More buttons
    /// stayed elements of the grid, under its bar, in Select Tabs too (2026-12-19).
    var outOfSight = false {
        didSet { if oldValue != outOfSight { exposeElements() } }
    }

    private var layout: ChatNativeLayout?
    /// The row's revision and disclosures this cell draws (set when configured): what its
    /// measurements are of, as a SwiftUI row's (`ChatRowCell.shown`). Without it the layout kept
    /// none of them, and a row laid out at its estimate went back to it on the next change above.
    var shown: ChatRowAttributes.Shown?
    /// The cell width its layout was made for (set when configured): a measurement at another
    /// width (a rotation before the new layout lands) is laid out but not kept.
    var layoutWidth: CGFloat = 0
    private var actions = ChatNativeActions()
    private var labels: [UILabel] = []
    /// The labels (by index) that show a markdown heading.
    private var headerLabels: Set<Int> = []
    private var symbols: [UIImageView] = []
    private var bars: [UIView] = []
    private var boxes: [UIView] = []
    private var separators: [UIView] = []
    private var scrollers: [ChatLineScroller] = []
    private var hits: [ChatNativeLayout.HitArea] = []
    private var moreButton: UIButton?
    private var copiedReset: Task<Void, Never>?
    /// The bubble's menu (`ChatNativeActions.contextMenu`), added to the first row that has one.
    private var menuInteraction: UIContextMenuInteraction?
    /// The bubble lifted while its menu shows (made once per menu: dismissal returns the same one).
    private var menuPreview: UITargetedPreview?
    private var menuShowing = false
    /// A menu row that acts once the menu has gone (Select Text needs the bubble back in place).
    private var afterMenu: (() -> Void)?
    /// Select Text on a folded message: it opens first, and the selection starts once it is drawn open.
    private var selectsWhenOpen = false
    /// The copy glyph a running copy morph goes back to.
    private var copiedGlyph: UIImage?
    private let rule = UIView()
    private var codeCard: ChatCodeCardView?
    private var table: ChatTableView?
    private let margin: CGFloat = 20
    /// The text the cell draws (a live selection ends when it changes) and where the last hold began.
    private var drawnText: [String] = []
    private var drawnHeight: CGFloat = 0
    private var heldPoint: CGPoint?
    /// The accessibility lists a live selection changed, to put back when it ends.
    private var savedAccessibility: [(container: NSObject, elements: [Any]?)] = []
    /// A hold on the row's text selects it in place: the word under the finger with handles, the
    /// loupe while held, then the edit menu's Copy, Look Up and Share, and the row's own rows
    /// (`selectionRows`). Never a lifted row and a menu (Aziz, 2026-12-03: "long-press must do
    /// text selection"); the row's actions are the answer's copy, share, retry and more buttons.
    private lazy var selection: InPlaceTextSelection = {
        let selection = InPlaceTextSelection(host: contentView) { [weak self] in self?.selectableLabels ?? [] }
        selection.shouldBegin = { [weak self] point in
            // The person's message: the hold is its menu's (Select Text there selects it).
            guard self?.actions.contextMenu == nil else { return false }
            self?.heldPoint = point
            return true
        }
        selection.extraMenu = { [weak self] _ in self?.selectionRows() ?? [] }
        // The transcript does not scroll under the finger while it drags the selection out.
        selection.onChange = { [weak self] selecting in
            self?.exposeSelection(selecting)
            guard selecting else { return }
            guard let list = self?.enclosingCollectionView() else {
                self?.enclosingTGList()?.cancelPan()
                return
            }
            list.panGestureRecognizer.isEnabled = false
            list.panGestureRecognizer.isEnabled = true
        }
        return selection
    }()
    #if DEBUG
    var costKind = "native"
    #endif

    override init(frame: CGRect) {
        super.init(frame: frame)
        rule.backgroundColor = .separator
        rule.isHidden = true
        contentView.addSubview(rule)
        // A layer's border color is a resolved CGColor: re-resolve it when light and dark switch.
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (cell: ChatNativeRowCell, _: UITraitCollection) in
            cell.updateBorderColors()
        }
        _ = selection
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        tap.cancelsTouchesInView = false
        contentView.addGestureRecognizer(tap)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func prepareForReuse() {
        super.prepareForReuse()
        selection.end()
        // A menu or a Select Text still pending is the previous row's.
        afterMenu = nil
        menuShowing = false
        menuPreview = nil
        selectsWhenOpen = false
    }

    func apply(_ layout: ChatNativeLayout, actions: ChatNativeActions) {
        // Another row, or this row's text changed or moved: a live selection would be of text not drawn.
        let text: [String] = switch layout.content {
        case .drawn(let drawn): drawn.texts.map(\.text.string)
        case .code(let code): [code.code]
        case .table(let table): [table.plainText]
        }
        if text != drawnText || layout.height != drawnHeight { selection.end() }
        // The lists are set again below; a selection that lives on is put back in them after.
        savedAccessibility = []
        drawnText = text
        drawnHeight = layout.height
        self.layout = layout
        self.actions = actions
        if actions.contextMenu != nil, menuInteraction == nil {
            let interaction = UIContextMenuInteraction(delegate: self)
            contentView.addInteraction(interaction)
            menuInteraction = interaction
        }
        var usedLabels = 0, usedSymbols = 0, usedBars = 0, usedBoxes = 0, usedSeparators = 0, usedScrollers = 0
        copiedReset?.cancel()
        copiedReset = nil
        copiedGlyph = nil
        hits = []
        moreButton?.isHidden = true
        isAccessibilityElement = false
        accessibilityLabel = nil
        accessibilityElements = nil
        codeCard?.isHidden = true
        table?.isHidden = true
        rule.isHidden = true
        switch layout.content {
        case .drawn(let drawn):
            for box in drawn.boxes {
                let view = usedBoxes < boxes.count ? boxes[usedBoxes] : newBox()
                usedBoxes += 1
                view.frame = box.frame.offsetBy(dx: margin, dy: 0)
                view.backgroundColor = box.fill
                view.layer.cornerRadius = box.radius
                view.layer.borderWidth = box.bordered ? 0.5 : 0
                view.layer.borderColor = Self.borderColor(traitCollection)
                view.isHidden = false
            }
            for line in drawn.separators {
                let view = usedSeparators < separators.count ? separators[usedSeparators] : newSeparator()
                usedSeparators += 1
                view.frame = line.offsetBy(dx: margin, dy: 0)
                view.isHidden = false
            }
            for scroller in drawn.scrollers {
                let view = usedScrollers < scrollers.count ? scrollers[usedScrollers] : newScroller()
                usedScrollers += 1
                view.frame = scroller.frame.offsetBy(dx: margin, dy: 0)
                view.apply(scroller)
                view.isHidden = false
            }
            headerLabels = []
            for text in drawn.texts {
                let label = usedLabels < labels.count ? labels[usedLabels] : newLabel()
                if text.isHeader { headerLabels.insert(usedLabels) }
                usedLabels += 1
                label.attributedText = text.text
                label.frame = text.frame.offsetBy(dx: margin, dy: 0)
                label.isHidden = false
            }
            for symbol in drawn.symbols {
                let view = usedSymbols < symbols.count ? symbols[usedSymbols] : newSymbol()
                usedSymbols += 1
                view.image = ChatSymbols.image(symbol.name, symbol.font)
                view.tintColor = symbol.color
                view.frame = symbol.frame.offsetBy(dx: margin, dy: 0)
                view.isHidden = false
            }
            for bar in drawn.bars {
                let view = usedBars < bars.count ? bars[usedBars] : newBar()
                usedBars += 1
                view.frame = bar.offsetBy(dx: margin, dy: 0)
                view.isHidden = false
            }
            if let line = drawn.rule {
                rule.frame = line.offsetBy(dx: margin, dy: 0)
                rule.isHidden = false
            }
            for mark in drawn.viewedMarks where actions.viewed.contains(mark.file) && mark.symbol < symbols.count {
                let view = symbols[mark.symbol]
                view.image = UIImage(systemName: "checkmark.circle.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13))
                view.tintColor = .cmuxMobileSuccess
            }
            hits = drawn.hits.map { area in
                var area = area
                area.frame = area.frame.offsetBy(dx: margin, dy: 0)
                return area
            }
            if let frame = drawn.menuButton, let more = actions.moreMenu {
                let button = moreButton ?? {
                    let button = UIButton(type: .custom)
                    button.showsMenuAsPrimaryAction = true
                    button.accessibilityLabel = "More"
                    button.accessibilityTraits = .button
                    contentView.addSubview(button)
                    moreButton = button
                    return button
                }()
                button.frame = frame.offsetBy(dx: margin, dy: 0)
                // Built when opened, not per configure. The deferred element takes the menu's
                // own rows: handed the menu itself, it drew one untitled row that opened it
                // as a submenu (the timestamp section and every action one tap further).
                button.menu = UIMenu(children: [UIDeferredMenuElement.uncached { completion in completion(more().children) }])
                button.isHidden = false
            }
            accessibilityElements = accessibilityTree(usedLabels: usedLabels, usedScrollers: usedScrollers)
        case .code(let code):
            let card = codeCard ?? {
                let card = ChatCodeCardView()
                contentView.addSubview(card)
                codeCard = card
                return card
            }()
            card.frame = CGRect(x: margin, y: 0, width: contentView.bounds.width - margin * 2, height: code.cardHeight)
            card.apply(code) { [weak self] in self?.actions.showAll() }
            card.isHidden = false
            accessibilityElements = [card]
        case .table(let layout):
            let view = table ?? {
                let view = ChatTableView()
                contentView.addSubview(view)
                table = view
                return view
            }()
            // Bleeds to the screen edges; the content keeps 8 pt at each end.
            view.frame = CGRect(x: 0, y: 0, width: contentView.bounds.width, height: layout.contentSize.height)
            let openLink = actions.openLink
            view.apply(layout, inset: margin - 8, openLink: openLink)
            view.isHidden = false
            accessibilityElements = [view]
        }
        for index in usedBoxes..<boxes.count { boxes[index].isHidden = true }
        for index in usedSeparators..<separators.count { separators[index].isHidden = true }
        for index in usedScrollers..<scrollers.count { scrollers[index].isHidden = true }
        for index in usedLabels..<labels.count { labels[index].isHidden = true }
        for index in usedSymbols..<symbols.count { symbols[index].isHidden = true }
        for index in usedBars..<bars.count { bars[index].isHidden = true }
        // The app's accessibility tree walks the content view's children, not the cell's own
        // list: without this a closed disclosure read as its bare text and a chevron "Forward",
        // no button (fleet simulator step 6e3909152bd42115b3975c3c). The cell keeps the list too,
        // for its readers (`setFindMarked`).
        exposeElements()
        if selectsWhenOpen, actions.contextMenu != nil, !hits.contains(where: \.isDisclosure) {
            selectsWhenOpen = false
            DispatchQueue.main.async { [weak self] in self?.selectMessageText() }
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // A width change lays the row out again; until then keep the card and table on the cell's width.
        if let codeCard, !codeCard.isHidden { codeCard.frame.size.width = contentView.bounds.width - margin * 2 }
        if let table, !table.isHidden { table.frame.size.width = contentView.bounds.width }
    }

    override func preferredLayoutAttributesFitting(_ attributes: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes {
        guard let layout, let fitted = attributes.copy() as? UICollectionViewLayoutAttributes else { return attributes }
        fitted.size.height = layout.height
        if abs(layoutWidth - attributes.size.width) < 0.5 { (fitted as? ChatRowAttributes)?.shown = shown }
        return fitted
    }

    private func newLabel() -> UILabel {
        let label = UILabel()
        label.numberOfLines = 0
        label.lineBreakMode = .byWordWrapping
        label.lineBreakStrategy = ChatNativeLayout.labelLineBreakStrategy
        // Text is drawn on a background thread at commit, as the Feed's rows do.
        label.layer.drawsAsynchronously = true
        contentView.addSubview(label)
        labels.append(label)
        return label
    }

    private func newSymbol() -> UIImageView {
        let view = UIImageView()
        view.contentMode = .center
        contentView.addSubview(view)
        symbols.append(view)
        return view
    }

    private func newBox() -> UIView {
        let view = UIView()
        view.layer.cornerCurve = .continuous
        contentView.insertSubview(view, at: 0)
        boxes.append(view)
        return view
    }

    private func newSeparator() -> UIView {
        let view = UIView()
        view.backgroundColor = .separator
        contentView.addSubview(view)
        separators.append(view)
        return view
    }

    private func newScroller() -> ChatLineScroller {
        let view = ChatLineScroller()
        contentView.addSubview(view)
        scrollers.append(view)
        return view
    }

    private func newBar() -> UIView {
        let view = UIView()
        view.backgroundColor = .separator
        view.layer.cornerRadius = 1.5
        contentView.addSubview(view)
        bars.append(view)
        return view
    }

    @objc private func tapped(_ tap: UITapGestureRecognizer) {
        // A tap while text is selected only clears the selection (`InPlaceTextSelection`).
        guard !selection.isSelecting else { return }
        let location = tap.location(in: contentView)
        if let match = hits.last(where: { $0.frame.contains(location) }) {
            perform(match.hit)
            return
        }
        if let url = link(at: location) { actions.openLink(url) }
    }

    /// The link at `location` (in the content view): in a table's cell or a text run; nil elsewhere.
    func link(at location: CGPoint) -> URL? {
        if let table, !table.isHidden, let url = table.link(at: contentView.convert(location, to: table)) { return url }
        for label in labels where !label.isHidden {
            let point = contentView.convert(location, to: label)
            if label.bounds.contains(point), let url = NativeMarkdownView.link(in: label, at: point, asDrawn: true) { return url }
        }
        return nil
    }

    /// A tap region's action, from a tap or an assistive technology's activation.
    func perform(_ hit: ChatNativeLayout.Hit) {
        if case .copyAnswer(let index) = hit, index < symbols.count {
            // The copy glyph morphs to a checkmark and back, with a light tap, as `AnswerActionRow`'s does.
            let view = symbols[index]
            let original = copiedReset == nil ? view.image : (copiedGlyph ?? view.image)
            copiedReset?.cancel()
            copiedGlyph = original
            copiedReset = CopyMorph.copied(view, restoring: original) { [weak self] in
                self?.copiedReset = nil
                self?.copiedGlyph = nil
            }
        }
        actions.hit(hit)
    }

    /// The file of the edit card at `location`: the last card header at or above it (each
    /// file's card starts with its Open Diff header).
    private func pressedFile(at location: CGPoint) -> String? {
        var file: String?
        for area in hits where area.frame.minY <= location.y {
            if case .openDiff(let id) = area.hit { file = id }
        }
        return file
    }

    // MARK: Accessibility

    /// What assistive technologies reach in a drawn row, in reading order: each text run not
    /// covered by a tap region (with its links as custom actions), each tap region as a button
    /// with its label, and the More menu.
    private func accessibilityTree(usedLabels: Int, usedScrollers: Int) -> [Any] {
        var items: [(frame: CGRect, element: Any)] = []
        // An edit card's diff lines, read with "Added" and "Removed" for their markers.
        for scroller in scrollers.prefix(usedScrollers) { items.append((scroller.frame, scroller)) }
        for (index, label) in labels.prefix(usedLabels).enumerated() {
            // A list's marker ("•", "3.") is not read on its own; its item is.
            let marker = label.attributedText.map { Self.isListMarker($0.string) } ?? false
            let covered = marker || hits.contains { $0.frame.contains(CGPoint(x: label.frame.midX, y: label.frame.midY)) }
            label.isAccessibilityElement = !covered
            label.accessibilityLabel = label.attributedText?.string
            label.accessibilityCustomActions = covered ? nil : linkActions(label)
            label.accessibilityTraits = (label.accessibilityCustomActions?.isEmpty ?? true) ? .staticText : [.staticText, .link]
            if headerLabels.contains(index) { label.accessibilityTraits.insert(.header) }
            if !covered { items.append((label.frame, label)) }
        }
        for (index, area) in hits.enumerated() {
            // Hit frames are in the content view's space (offset by the margin, as the labels are).
            let element = ChatHitElement(accessibilityContainer: contentView)
            element.accessibilityFrameInContainerSpace = area.frame
            var label = area.label
            if let file = area.file, actions.viewed.contains(file) { label += ", viewed" }
            element.accessibilityLabel = label
            element.accessibilityTraits = .button
            // A drawn disclosure is always a closed one; open, its row is SwiftUI, which says "Expanded".
            if area.isDisclosure {
                element.accessibilityHint = "Shows details"
                element.accessibilityValue = "Collapsed"
            }
            element.activate = { [weak self] in
                guard let self, index < self.hits.count else { return }
                self.perform(self.hits[index].hit)
            }
            items.append((area.frame, element))
        }
        if let more = moreButton, !more.isHidden { items.append((more.frame, more)) }
        return items.sorted { $0.frame.minY != $1.frame.minY ? $0.frame.minY < $1.frame.minY : $0.frame.minX < $1.frame.minX }.map(\.element)
    }

    /// "Open <link text>" for each link in the label's text.
    private func linkActions(_ label: UILabel) -> [UIAccessibilityCustomAction]? {
        Self.linkActions(label) { [weak self] url in self?.actions.openLink(url) }
    }

    /// "Open <link text>" for each link in the label's text (a row's text runs, a table's cells).
    static func linkActions(_ label: UILabel, open: @escaping (URL) -> Void) -> [UIAccessibilityCustomAction]? {
        guard let text = label.attributedText, text.length > 0 else { return nil }
        var actions: [UIAccessibilityCustomAction] = []
        text.enumerateAttribute(NativeMarkdownLayout.linkKey, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            guard let url = value as? URL else { return }
            let name = (text.string as NSString).substring(with: range).trimmingCharacters(in: .whitespaces)
            actions.append(UIAccessibilityCustomAction(name: "Open \(name)") { _ in
                open(url)
                return true
            })
        }
        return actions.isEmpty ? nil : actions
    }

    static func isListMarker(_ text: String) -> Bool {
        text == "•" || text == "◦" || (text.hasSuffix(".") && !text.dropLast().isEmpty && text.dropLast().allSatisfy(\.isNumber))
    }

    private static func borderColor(_ traits: UITraitCollection) -> CGColor {
        UIColor.separator.withAlphaComponent(0.5).resolvedColor(with: traits).cgColor
    }

    private func updateBorderColors() {
        for box in boxes where box.layer.borderWidth > 0 { box.layer.borderColor = Self.borderColor(traitCollection) }
    }

    #if DEBUG
    /// The accessibility tree as text (the rig's `CMUX_MOBILE_CHAT_AXLOG=1` check).
    func accessibilityDescription() -> String {
        func flatten(_ items: [Any]) -> [Any] {
            items.flatMap { item -> [Any] in
                if let container = item as? NSObject, let inner = container.accessibilityElements, !inner.isEmpty { return flatten(inner) }
                return [item]
            }
        }
        let elements = flatten(accessibilityElements ?? [])
        return elements.map { item -> String in
            guard let element = item as? NSObject else { return "?" }
            let actions = element.accessibilityCustomActions?.map(\.name).joined(separator: ",") ?? ""
            let traits = element.accessibilityTraits.contains(.button) ? "button" : (element.accessibilityTraits.contains(.link) ? "link" : "text")
            return "[\(traits)] \(element.accessibilityLabel ?? "")" + (actions.isEmpty ? "" : " {\(actions)}")
        }.joined(separator: " | ")
    }
    #endif

    // MARK: Selection

    /// The labels a hold selects from: the row's text runs, a code card's code and a table's cells.
    private var selectableLabels: [UILabel] {
        var all = labels.filter { !$0.isHidden }
        if let codeCard, !codeCard.isHidden { all.append(contentsOf: codeCard.codeLabels) }
        if let table, !table.isHidden { all += table.cellLabels }
        return all
    }

    /// The rows the edit menu shows after the system's for the held text: a link's Open Link and
    /// Copy Link, then the row's own (`ChatNativeActions.selectionMenu`).
    private func selectionRows() -> [UIMenuElement] {
        let point = heldPoint ?? .zero
        var rows: [UIMenuElement] = []
        if let url = link(at: point) { rows += Self.linkMenu(url) { [weak self] in self?.actions.openLink($0) } }
        if let own = actions.selectionMenu?(pressedFile(at: point)) { rows += own }
        return rows
    }

    /// The content view's elements: the cell's list, or none while the chat is out of sight. The
    /// app's accessibility tree walks the content view, so a copy made when configured stayed there.
    private func exposeElements() {
        contentView.accessibilityElementsHidden = outOfSight
        contentView.accessibilityElements = outOfSight ? [] : accessibilityElements
        if !outOfSight, selection.isSelecting { exposeSelection(true) }
    }

    /// While a selection lives, its stand-in text view takes the held label's place in the
    /// accessibility tree, and the row's own lists come back when it ends. The row lists its
    /// elements itself, so without this VoiceOver (and UI tests) could not reach the selection.
    private func exposeSelection(_ selecting: Bool) {
        for saved in savedAccessibility { saved.container.accessibilityElements = saved.elements }
        savedAccessibility = []
        guard selecting, let standIn = Self.standIn(in: contentView) else { return }
        var containers: [NSObject] = [contentView]
        if let codeCard, !codeCard.isHidden { containers.append(codeCard) }
        if let table, !table.isHidden { containers.append(table) }
        var placed = false
        for container in containers {
            guard let elements = container.accessibilityElements,
                  let index = elements.firstIndex(where: { element in
                      guard let label = element as? UILabel else { return false }
                      return label.superview === standIn.superview && label.frame == standIn.frame
                  }) else { continue }
            savedAccessibility.append((container, elements))
            var swapped = elements
            swapped[index] = standIn
            container.accessibilityElements = swapped
            placed = true
            break
        }
        if !placed {
            // The held label was not read on its own (under a tap region): the selection leads the row.
            savedAccessibility.append((contentView, contentView.accessibilityElements))
            contentView.accessibilityElements = [standIn] + (contentView.accessibilityElements ?? [])
        }
        UIAccessibility.post(notification: .layoutChanged, argument: standIn)
    }

    private static func standIn(in view: UIView) -> UIView? {
        if view.accessibilityIdentifier == InPlaceTextSelection.identifier { return view }
        for sub in view.subviews { if let found = standIn(in: sub) { return found } }
        return nil
    }

    /// The Telegram-style list the row is in (`chat.telegram`), which owns the scroll's pan there.
    private func enclosingTGList() -> TGListView? {
        var view = superview
        while let current = view, !(current is TGListView) { view = current.superview }
        return view as? TGListView
    }

    private func enclosingCollectionView() -> UICollectionView? {
        var view = superview
        while let current = view, !(current is UICollectionView) { view = current.superview }
        return view as? UICollectionView
    }

    /// A held link's rows: Open Link, then Copy Link, which copies its address.
    static func linkMenu(_ url: URL, open: @escaping (URL) -> Void) -> [UIMenuElement] {
        [
            UIAction(title: String(localized: "mobile.agentChat.menu.openLink", defaultValue: "Open Link", bundle: .module),
                     image: UIImage(systemName: "arrow.up.right.square")) { _ in open(url) },
            UIAction(title: String(localized: "mobile.agentChat.menu.copyLink", defaultValue: "Copy Link", bundle: .module),
                     image: UIImage(systemName: "link")) { _ in copyLink(url) },
        ]
    }

    /// Puts `url` on `pasteboard` as a URL and as its address.
    static func copyLink(_ url: URL, to pasteboard: UIPasteboard = .general) {
        pasteboard.items = [[UTType.url.identifier: url, UTType.plainText.identifier: url.absoluteString]]
    }
}

extension ChatNativeRowCell: UIContextMenuInteractionDelegate {
    /// The bubble a hold opens the menu over (the row's first box), in the content view.
    private var menuBubble: CGRect? {
        guard actions.contextMenu != nil, let layout, case .drawn(let drawn) = layout.content, let box = drawn.boxes.first else { return nil }
        return box.frame.offsetBy(dx: margin, dy: 0)
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        guard let make = actions.contextMenu, !selection.isSelecting, let bubble = menuBubble, bubble.contains(location) else { return nil }
        menuPreview = nil
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            make { [weak self] in
                guard let self else { return }
                if self.menuShowing { self.afterMenu = { [weak self] in self?.selectMessageText() } } else { self.selectMessageText() }
            }
        }
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configuration: UIContextMenuConfiguration,
                                highlightPreviewForItemWithIdentifier identifier: any NSCopying) -> UITargetedPreview? {
        bubblePreview()
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configuration: UIContextMenuConfiguration,
                                dismissalPreviewForItemWithIdentifier identifier: any NSCopying) -> UITargetedPreview? {
        // The row was reused or redrawn while the menu showed: it fades out where it is.
        guard menuBubble != nil else { return nil }
        return bubblePreview()
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, willDisplayMenuFor configuration: UIContextMenuConfiguration,
                                animator: (any UIContextMenuInteractionAnimating)?) {
        menuShowing = true
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, willEndFor configuration: UIContextMenuConfiguration,
                                animator: (any UIContextMenuInteractionAnimating)?) {
        let finish: () -> Void = { [weak self] in
            guard let self else { return }
            self.menuShowing = false
            self.menuPreview = nil
            let action = self.afterMenu
            self.afterMenu = nil
            action?()
        }
        if let animator { animator.addCompletion(finish) } else { finish() }
    }

    /// The bubble as drawn (its text with it), lifted from where it is: a snapshot, since the
    /// bubble and its text are sibling views.
    private func bubblePreview() -> UITargetedPreview? {
        if let menuPreview { return menuPreview }
        guard let bubble = menuBubble,
              let snapshot = contentView.resizableSnapshotView(from: bubble, afterScreenUpdates: false, withCapInsets: .zero) else { return nil }
        let parameters = UIPreviewParameters()
        parameters.visiblePath = UIBezierPath(roundedRect: CGRect(origin: .zero, size: bubble.size), cornerRadius: 20)
        parameters.backgroundColor = .clear
        let preview = UITargetedPreview(view: snapshot, parameters: parameters,
                                        target: UIPreviewTarget(container: contentView, center: CGPoint(x: bubble.midX, y: bubble.midY)))
        menuPreview = preview
        return preview
    }

    /// Select Text: the message's text selected in place, all of it, with handles and the edit menu.
    /// A folded message (`PromptFold`) opens first: its label holds only the lines it shows.
    func selectMessageText() {
        guard actions.contextMenu != nil, let label = labels.first, !label.isHidden, label.window != nil else { return }
        if let fold = hits.first(where: \.isDisclosure) {
            selectsWhenOpen = true
            perform(fold.hit)
            return
        }
        heldPoint = nil
        selection.selectAll(in: label, endingOn: enclosingCollectionView()?.panGestureRecognizer ?? enclosingTGList()?.panGestureRecognizer)
    }

    #if DEBUG
    /// The bubble's menu, as a hold would open it (tests).
    func bubbleMenu(selectText: @escaping () -> Void = {}) -> UIMenu? { actions.contextMenu?(selectText) }
    var hasBubbleMenu: Bool { menuInteraction != nil && actions.contextMenu != nil }
    var isSelectingText: Bool { selection.isSelecting }
    #endif
}

/// `CodeCard` in UIKit: the code background, a 0.5 pt border and 20 pt continuous corners, a
/// 40 pt header with the language and a copy button, the code in a horizontal scroll area
/// with a trailing fade while more is off screen, and "Show all N lines" over a fade when capped.
@MainActor
final class ChatCodeCardView: UIView, UIScrollViewDelegate {
    private let glyph = UIImageView()
    private let title = UILabel()
    private let copy = UIButton(type: .system)
    /// The copy button's glyph, its own view so it can morph to a checkmark and back.
    private let copyGlyph = UIImageView()
    private let scroll = UIScrollView()
    /// The code's labels (`Code.pieces`), kept across reuse.
    private var bodies: [UILabel] = []
    private let fade = CAGradientLayer()
    private let capFade = CAGradientLayer()
    private let capView = UIView()
    private let showAll = UIButton(type: .system)
    private var code = ""
    private var capped = false
    #if DEBUG
    /// The code labels showing (tests).
    private(set) var drawnPieces = 0
    #endif
    private var showAllAction: () -> Void = {}
    private var copiedReset: Task<Void, Never>?
    /// The pieces whose text is not set yet (`fillPieces`), and their text.
    private var unfilled: [Int: NSAttributedString] = [:]
    private var fillLink: CADisplayLink?
    /// Where Copy writes (`.general`; a test hands in a named one: a hostless test has no general pasteboard).
    var pasteboard: UIPasteboard = .general

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .cmuxMobileCodeBackground
        layer.cornerRadius = 20
        layer.cornerCurve = .continuous
        layer.borderWidth = 0.5
        clipsToBounds = true
        glyph.tintColor = .secondaryLabel
        glyph.contentMode = .center
        title.lineBreakMode = .byTruncatingMiddle
        copy.tintColor = .secondaryLabel
        copyGlyph.tintColor = .secondaryLabel
        copyGlyph.contentMode = .center
        copyGlyph.isUserInteractionEnabled = false
        copy.addSubview(copyGlyph)
        // A UIAction, not a target and selector: `sendActions` reaches it without a UIApplication
        // (the package's tests run hostless), as the conversation header's buttons.
        copy.addAction(UIAction { [weak self] _ in self?.copyCode() }, for: .touchUpInside)
        copy.accessibilityLabel = "Copy code"
        scroll.showsHorizontalScrollIndicator = false
        scroll.showsVerticalScrollIndicator = false
        scroll.alwaysBounceVertical = false
        scroll.delegate = self
        fade.startPoint = CGPoint(x: 0, y: 0.5)
        fade.endPoint = CGPoint(x: 1, y: 0.5)
        scroll.layer.mask = fade
        capView.layer.addSublayer(capFade)
        showAll.addTarget(self, action: #selector(showAllTapped), for: .touchUpInside)
        capView.addSubview(showAll)
        for view in [glyph, title, copy, scroll, capView] as [UIView] { addSubview(view) }
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: ChatCodeCardView, _: UITraitCollection) in view.updateColors() }
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func apply(_ layout: ChatNativeLayout.Code, showAll action: @escaping () -> Void) {
        code = layout.code
        capped = layout.capped
        showAllAction = action
        glyph.image = UIImage(systemName: layout.symbol, withConfiguration: Self.headerSymbol)
        title.attributedText = layout.title
        setCopied(false)
        while bodies.count < layout.pieces.count {
            let label = UILabel()
            label.numberOfLines = 0
            label.lineBreakStrategy = ChatNativeLayout.labelLineBreakStrategy
            label.layer.drawsAsynchronously = true
            scroll.addSubview(label)
            bodies.append(label)
        }
        unfilled = [:]
        for (index, label) in bodies.enumerated() {
            guard index < layout.pieces.count else {
                label.isHidden = true
                label.attributedText = nil
                continue
            }
            let piece = layout.pieces[index]
            label.isHidden = false
            label.frame = piece.frame.offsetBy(dx: 16, dy: 4)
            label.isAccessibilityElement = index == 0
            if index == 0 || layout.pieces.count <= 2 {
                label.attributedText = piece.text
            } else {
                // Set by `fillPieces`: the ones in view now, the rest a frame at a time.
                label.attributedText = nil
                unfilled[index] = piece.text
            }
        }
        fillPieces(all: false)
        let body = bodies.first ?? UILabel()
        scroll.contentSize = CGSize(width: layout.bodySize.width + 32, height: 4 + layout.bodySize.height + 16)
        scroll.contentOffset = .zero
        capView.isHidden = !layout.capped
        showAll.setAttributedTitle(layout.showAll, for: .normal)
        // Explicit labels and traits: what assistive technologies reach does not depend on
        // UIKit filling them in.
        title.accessibilityLabel = layout.title.string
        title.accessibilityTraits = .header
        body.isAccessibilityElement = true
        body.accessibilityLabel = layout.code
        body.accessibilityTraits = .staticText
        copy.accessibilityTraits = .button
        showAll.accessibilityLabel = layout.showAll.string
        showAll.accessibilityTraits = .button
        accessibilityElements = [title, body, copy] + (layout.capped ? [showAll] : [])
        #if DEBUG
        drawnPieces = layout.pieces.count
        #endif
        setNeedsLayout()
    }

    /// A long card's code labels, drawn at the commit after their text is set: all of a 420-line card's (7
    /// labels, 9,000 pt) were 36 ms of the frame a Show all tapped (the chat bench's expand pass). The pieces
    /// in view (and a screen around them) get their text now, the rest one a frame, nearest first, so no frame
    /// draws much more than the screen shows. `all`: every one now (tests).
    private func fillPieces(all: Bool, tick: Bool = false) {
        guard !unfilled.isEmpty else {
            stopFilling()
            return
        }
        let shown = visibleCodeRect()
        let near = shown.map { $0.insetBy(dx: 0, dy: -max($0.height, 400)) }
        for index in unfilled.keys.sorted() where all || near.map({ bodies[index].frame.intersects($0) }) == true {
            bodies[index].attributedText = unfilled.removeValue(forKey: index)
        }
        // A frame of the link: one more, the nearest to what shows (the top when the card is in no window).
        if tick {
            let center = shown?.midY ?? 0
            if let next = unfilled.keys.min(by: { abs(bodies[$0].frame.midY - center) < abs(bodies[$1].frame.midY - center) }) {
                bodies[next].attributedText = unfilled.removeValue(forKey: next)
            }
        }
        if unfilled.isEmpty { stopFilling() } else if fillLink == nil { startFilling() }
    }

    /// The part of the code's scroll content the window shows (nil: the card is in no window).
    private func visibleCodeRect() -> CGRect? {
        guard let window else { return nil }
        let shown = scroll.convert(scroll.bounds, to: window).intersection(window.bounds)
        guard !shown.isNull, !shown.isEmpty else { return CGRect(x: 0, y: scroll.contentOffset.y, width: 1, height: 0) }
        return window.convert(shown, to: scroll)
    }

    private func startFilling() {
        let link = CADisplayLink(target: ChatCodeFillTarget(self), selector: #selector(ChatCodeFillTarget.tick))
        link.add(to: .main, forMode: .common)
        fillLink = link
    }

    private func stopFilling() {
        fillLink?.invalidate()
        fillLink = nil
    }

    fileprivate func fillTick() { fillPieces(all: false, tick: true) }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { stopFilling() } else if !unfilled.isEmpty { fillPieces(all: false) }
    }

    #if DEBUG
    /// Every piece's text set now (tests).
    func fillAllPieces() { fillPieces(all: true) }
    /// Pieces still waiting for their text (tests).
    var unfilledPieces: Int { unfilled.count }
    #endif

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = bounds.width
        let titleHeight = ceil(title.font?.lineHeight ?? 18)
        glyph.frame = CGRect(x: 16, y: 0, width: 16, height: 40)
        let titleWidth = min(title.intrinsicContentSize.width, width - 16 - 22 - 44)
        title.frame = CGRect(x: 16 + 16 + 6, y: (40 - titleHeight) / 2, width: max(titleWidth, 0), height: titleHeight)
        copy.frame = CGRect(x: width - 8 - 38, y: -2, width: 44, height: 44)
        copyGlyph.frame = copy.bounds
        scroll.frame = CGRect(x: 0, y: 40, width: width, height: bounds.height - 40)
        if !capped, scroll.contentSize.width <= width { scroll.contentSize.width = width }
        capView.frame = CGRect(x: 0, y: bounds.height - 88, width: width, height: 88)
        capFade.frame = CGRect(x: 0, y: 0, width: width, height: 48)
        showAll.frame = CGRect(x: 0, y: 48, width: width, height: 40)
        updateFade()
        // Its place is known now: the pieces in view get their text before this frame commits.
        if !unfilled.isEmpty { fillPieces(all: false) }
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) { updateFade() }

    /// `trailingOverflowFade`: 16 pt at the trailing edge while more code is off screen.
    private func updateFade() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fade.frame = CGRect(origin: scroll.contentOffset, size: scroll.bounds.size)
        let more = scroll.contentOffset.x + scroll.bounds.width < scroll.contentSize.width - 1
        let width = max(scroll.bounds.width, 1)
        fade.colors = [UIColor.black.cgColor, UIColor.black.cgColor, (more ? UIColor.clear : UIColor.black).cgColor]
        fade.locations = [0, NSNumber(value: Double(1 - 16 / width)), 1]
        CATransaction.commit()
    }

    private func updateColors() {
        layer.borderColor = UIColor.separator.withAlphaComponent(0.5).resolvedColor(with: traitCollection).cgColor
        let background = UIColor.cmuxMobileCodeBackground.resolvedColor(with: traitCollection)
        capFade.colors = [background.withAlphaComponent(0).cgColor, background.cgColor]
        showAll.backgroundColor = background
    }

    /// The header's glyphs, the language's and the copy button's: one size. The copy glyph was 15 pt and stood
    /// out of the "</> Swift" line (Aziz, 2026-12-04: "the copy button could benefit from being smaller"). Its
    /// 44 pt target stays.
    static let headerSymbol = UIImage.SymbolConfiguration(pointSize: 13)
    static let copyImage = UIImage(systemName: "doc.on.doc", withConfiguration: headerSymbol)

    /// The code a hold selects from (`ChatNativeRowCell.selectableLabels`).
    var codeLabel: UILabel { bodies.first ?? UILabel() }
    /// Every label of the code showing (a long card's pieces).
    var codeLabels: [UILabel] { bodies.filter { !$0.isHidden } }

    /// The copy glyph at rest (a reused card drops a running morph).
    private func setCopied(_ copied: Bool) {
        copiedReset?.cancel()
        copiedReset = nil
        copyGlyph.image = Self.copyImage
        copy.accessibilityLabel = "Copy code"
    }

    /// Copies the code: the glyph morphs to a checkmark and back, with a light tap (`CodeCard`'s).
    private func copyCode() {
        pasteboard.string = code
        copiedReset?.cancel()
        copy.accessibilityLabel = "Copied"
        copiedReset = CopyMorph.copied(copyGlyph, restoring: Self.copyImage) { [weak self] in
            self?.copy.accessibilityLabel = "Copy code"
            self?.copiedReset = nil
        }
    }

    #if DEBUG
    /// The copy glyph's image, for tests.
    var copyGlyphImage: UIImage? { copyGlyph.image }
    /// The running morph back to the copy glyph, for tests: they await it, not a clock. Polling the glyph
    /// against a 10 s clock failed in every full kit run of 2026-12-14 (cmux#83676, #83679, #83674).
    var copyMorphBack: Task<Void, Never>? { copiedReset }
    #endif

    @objc private func showAllTapped() { showAllAction() }
}

/// `ChatCodeCardView`'s display link target, held weakly so the link never keeps the card.
private final class ChatCodeFillTarget: NSObject {
    weak var card: ChatCodeCardView?
    init(_ card: ChatCodeCardView) { self.card = card }
    @MainActor @objc func tick() { card?.fillTick() }
}

/// `MarkdownTableView` in UIKit: the grid in a horizontal scroll area with a trailing fade.
@MainActor
final class ChatTableView: UIScrollView, UIScrollViewDelegate {
    private var labels: [UILabel] = []
    private var rules: [UIView] = []
    private let fade = CAGradientLayer()

    /// The shown cells' text, which a hold selects from (`ChatNativeRowCell.selectableLabels`).
    var cellLabels: [UILabel] { labels.filter { !$0.isHidden } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        alwaysBounceVertical = false
        delegate = self
        fade.startPoint = CGPoint(x: 0, y: 0.5)
        fade.endPoint = CGPoint(x: 1, y: 0.5)
        layer.mask = fade
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The link under `point` (in the table's coordinates), if any cell draws one there.
    func link(at point: CGPoint) -> URL? {
        for label in labels where !label.isHidden {
            let inLabel = convert(point, to: label)
            if label.bounds.contains(inLabel), let url = NativeMarkdownView.link(in: label, at: inLabel, asDrawn: true) { return url }
        }
        return nil
    }

    func apply(_ table: ChatNativeLayout.Table, inset: CGFloat, openLink: @escaping (URL) -> Void) {
        for (index, cell) in table.cells.enumerated() {
            let label: UILabel
            if index < labels.count {
                label = labels[index]
            } else {
                label = UILabel()
                label.numberOfLines = 0
                label.lineBreakStrategy = ChatNativeLayout.labelLineBreakStrategy
                label.layer.drawsAsynchronously = true
                addSubview(label)
                labels.append(label)
            }
            label.attributedText = cell.text
            label.accessibilityLabel = cell.text.string
            label.accessibilityCustomActions = ChatNativeRowCell.linkActions(label, open: openLink)
            label.accessibilityTraits = label.accessibilityCustomActions == nil ? .staticText : [.staticText, .link]
            label.frame = cell.frame.offsetBy(dx: inset, dy: 0)
            label.isHidden = false
        }
        accessibilityElements = Array(labels.prefix(table.cells.count))
        for index in table.cells.count..<labels.count { labels[index].isHidden = true }
        for (index, frame) in table.rules.enumerated() {
            let rule: UIView
            if index < rules.count {
                rule = rules[index]
            } else {
                rule = UIView()
                rule.backgroundColor = .separator
                addSubview(rule)
                rules.append(rule)
            }
            rule.frame = frame.offsetBy(dx: inset, dy: 0)
            rule.isHidden = false
        }
        for index in table.rules.count..<rules.count { rules[index].isHidden = true }
        contentSize = CGSize(width: table.contentSize.width + inset * 2, height: table.contentSize.height)
        contentOffset = .zero
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateFade()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) { updateFade() }

    private func updateFade() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fade.frame = CGRect(origin: contentOffset, size: bounds.size)
        let more = contentOffset.x + bounds.width < contentSize.width - 1
        let width = max(bounds.width, 1)
        fade.colors = [UIColor.black.cgColor, UIColor.black.cgColor, (more ? UIColor.clear : UIColor.black).cgColor]
        fade.locations = [0, NSNumber(value: Double(1 - 16 / width)), 1]
        CATransaction.commit()
    }
}
#endif

#if os(iOS)
/// Diff lines that scroll sideways under a card's header, with `trailingOverflowFade`.
@MainActor
final class ChatLineScroller: UIScrollView, UIScrollViewDelegate {
    private let label = UILabel()
    private let fade = CAGradientLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        alwaysBounceVertical = false
        delegate = self
        label.numberOfLines = 0
        label.lineBreakStrategy = ChatNativeLayout.labelLineBreakStrategy
        label.layer.drawsAsynchronously = true
        addSubview(label)
        fade.startPoint = CGPoint(x: 0, y: 0.5)
        fade.endPoint = CGPoint(x: 1, y: 0.5)
        layer.mask = fade
        isAccessibilityElement = true
        accessibilityTraits = .staticText
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The diff lines as VoiceOver reads them: each line with "Added" or "Removed" for its
    /// marker (built when read, not per configure).
    override var accessibilityLabel: String? {
        get { label.attributedText.map { Self.spoken($0.string) } }
        set {}
    }

    static func spoken(_ lines: String) -> String {
        lines.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            if line.hasPrefix("+\t") { return "Added: " + line.dropFirst(2) }
            if line.hasPrefix("−\t") { return "Removed: " + line.dropFirst(2) }
            if line.hasPrefix(" \t") { return String(line.dropFirst(2)) }
            return String(line)
        }.joined(separator: "\n")
    }

    func apply(_ scroller: ChatNativeLayout.Scroller) {
        label.attributedText = scroller.text.text
        label.frame = scroller.text.frame
        contentSize = CGSize(width: max(scroller.contentWidth, bounds.width), height: scroller.frame.height)
        contentOffset = .zero
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if contentSize.width < bounds.width { contentSize.width = bounds.width }
        updateFade()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) { updateFade() }

    private func updateFade() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fade.frame = CGRect(origin: contentOffset, size: bounds.size)
        let more = contentOffset.x + bounds.width < contentSize.width - 1
        let width = max(bounds.width, 1)
        fade.colors = [UIColor.black.cgColor, UIColor.black.cgColor, (more ? UIColor.clear : UIColor.black).cgColor]
        fade.locations = [0, NSNumber(value: Double(1 - 16 / width)), 1]
        CATransaction.commit()
    }
}
#endif

#if os(iOS)
/// A tap region of a drawn row as an accessibility button.
final class ChatHitElement: UIAccessibilityElement {
    var activate: (@MainActor () -> Void)?

    override func accessibilityActivate() -> Bool {
        guard let activate else { return false }
        MainActor.assumeIsolated { activate() }
        return true
    }
}
#endif
