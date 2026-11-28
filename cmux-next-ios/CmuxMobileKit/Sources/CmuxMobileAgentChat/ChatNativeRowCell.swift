#if os(iOS)
import CmuxMobileDesign
import CmuxMobileMarkdown
import UIKit
import UniformTypeIdentifiers

/// What a native row's views do with the person's input (links, copy and share of the
/// whole message, showing a long code card in full).
@MainActor
struct ChatNativeActions {
    var openLink: (URL) -> Void = { _ in }
    /// The whole message the block belongs to (nil for the session line).
    var message: (() -> String)?
    var showAll: () -> Void = {}
    /// A tap region's action (disclosures, diffs, the action row).
    var hit: (ChatNativeLayout.Hit) -> Void = { _ in }
    /// The row's long-press menu (nil: none), given the file id of the edit card pressed (a
    /// multi-file snippet), and the action row's "More" menu.
    var menu: ((_ pressedFile: String?) -> UIMenu?)?
    var moreMenu: (() -> UIMenu)?
    /// The files the edited-files card shows as viewed (by index).
    var viewed: Set<Int> = []
}

/// A transcript row drawn by UIKit from a `ChatNativeLayout` laid out off the main thread:
/// it never sizes itself (its height came with the layout) and reuses its views.
@MainActor
final class ChatNativeRowCell: UICollectionViewCell, UIContextMenuInteractionDelegate, UIGestureRecognizerDelegate {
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
    private let rule = UIView()
    private var codeCard: ChatCodeCardView?
    private var table: ChatTableView?
    private let margin: CGFloat = 20
    /// Holding on text selects the word in place (Leo, 2026-11-23), instead of lifting the row
    /// into a context menu; the menu stays for links and for spots with no text.
    private let inlineSelection = ChatInlineSelectionDriver()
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
        contentView.addInteraction(UIContextMenuInteraction(delegate: self))
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(held(_:)))
        hold.delegate = self
        contentView.addGestureRecognizer(hold)
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        tap.cancelsTouchesInView = false
        contentView.addGestureRecognizer(tap)
        // A live selection is one of the row's accessibility elements (the list is explicit).
        inlineSelection.onChange = { [weak self] selection in
            guard let self else { return }
            let row = self.accessibilityElements ?? []
            self.contentView.accessibilityElements = selection.map { row + [$0] } ?? row
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func apply(_ layout: ChatNativeLayout, actions: ChatNativeActions) {
        inlineSelection.end()
        self.layout = layout
        self.actions = actions
        var usedLabels = 0, usedSymbols = 0, usedBars = 0, usedBoxes = 0, usedSeparators = 0, usedScrollers = 0
        copiedReset?.cancel()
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
                view.layer.borderWidth = box.bordered ? 1 / max(traitCollection.displayScale, 1) : 0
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
        contentView.accessibilityElements = accessibilityElements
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
        // A tap ends a selection, and does nothing else.
        if inlineSelection.selection != nil {
            inlineSelection.end()
            return
        }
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
            let view = symbols[index]
            let original = view.image
            view.image = UIImage(systemName: "checkmark", withConfiguration: view.image?.symbolConfiguration)
            UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.7)
            UIAccessibility.post(notification: .announcement, argument: "Copied")
            copiedReset?.cancel()
            copiedReset = Task { @MainActor [weak view] in
                try? await Task.sleep(for: .seconds(1.5))
                guard !Task.isCancelled else { return }
                view?.image = original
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

    // MARK: Hold to select

    /// The text under `location` (in the content view) that a hold selects in: the label, and
    /// the view the selection goes in (the content view, or the code card's or table's scroll
    /// area, so it moves with them). nil off text, and on a link (whose menu opens instead).
    private func selectableText(at location: CGPoint) -> (label: UILabel, container: UIView)? {
        guard let layout, link(at: location) == nil else { return nil }
        switch layout.content {
        case .drawn:
            for label in labels where !label.isHidden && label.frame.contains(location) {
                guard let text = label.attributedText, text.length > 0, !Self.isListMarker(text.string) else { continue }
                return (label, contentView)
            }
            return nil
        case .code:
            guard let codeCard, !codeCard.isHidden else { return nil }
            return codeCard.selectableText(at: contentView.convert(location, to: codeCard))
        case .table:
            guard let table, !table.isHidden else { return nil }
            return table.selectableLabel(at: contentView.convert(location, to: table)).map { ($0, table as UIView) }
        }
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer is UILongPressGestureRecognizer, gestureRecognizer.view === contentView else {
            return super.gestureRecognizerShouldBegin(gestureRecognizer)
        }
        return selectableText(at: gestureRecognizer.location(in: contentView)) != nil
    }

    @objc private func held(_ press: UILongPressGestureRecognizer) {
        if press.state == .began {
            let location = press.location(in: contentView)
            guard let target = selectableText(at: location) else { return }
            let point = contentView.convert(location, to: target.container)
            let began = inlineSelection.begin(on: target.label, at: point, in: target.container) { [weak self] in
                self?.rowMenuElements(at: location) ?? []
            }
            // The transcript does not scroll under the finger while it extends the selection.
            if began, let list = enclosingScrollView() {
                list.panGestureRecognizer.isEnabled = false
                list.panGestureRecognizer.isEnabled = true
            }
            return
        }
        inlineSelection.track(press)
    }

    private func enclosingScrollView() -> UIScrollView? {
        var view = superview
        while let current = view, !(current is UICollectionView) { view = current.superview }
        return view as? UIScrollView
    }

    /// The row's long-press menu rows, for the selection's edit menu: everything but Select Text
    /// (the selection is already there).
    private func rowMenuElements(at location: CGPoint) -> [UIMenuElement] {
        guard let layout else { return [] }
        let elements: [UIMenuElement]
        switch layout.content {
        case .code(let code): elements = Self.codeMenu(code.code, language: code.language)
        case .table(let table):
            elements = [UIAction(title: "Copy Table", image: UIImage(systemName: "doc.on.doc")) { _ in UIPasteboard.general.string = table.plainText }]
        case .drawn:
            if let menu = actions.menu { elements = menu(pressedFile(at: location))?.children ?? [] }
            else if let message = actions.message { elements = Self.messageMenu(message) }
            else { elements = [] }
        }
        return Self.withoutSelectText(elements)
    }

    /// `elements` with every Select Text row taken out (inline groups kept).
    static func withoutSelectText(_ elements: [UIMenuElement]) -> [UIMenuElement] {
        elements.compactMap { element in
            if let action = element as? UIAction { return action.identifier == ChatSelectText.actionID ? nil : action }
            if let menu = element as? UIMenu {
                let children = withoutSelectText(menu.children)
                return children.isEmpty ? nil : menu.replacingChildren(children)
            }
            return element
        }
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
            element.accessibilityIdentifier = area.identifier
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
        CmuxMobileContentSurface.line(.card).resolvedColor(with: traits).cgColor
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

    // MARK: Menu

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        guard let layout else { return nil }
        // On text, a hold selects the word instead (`held`): no lifted row.
        if selectableText(at: location) != nil { return nil }
        // A long-press on a link leads with Open Link and Copy Link (Leo, 2026-11-09: "feel like this
        // should have a copy link button"), above the block's or message's own rows.
        let linkRows = link(at: location).map { url in Self.linkMenu(url) { [weak self] in self?.actions.openLink($0) } } ?? []
        var items: [UIMenuElement] = []
        switch layout.content {
        case .code(let code):
            items = Self.codeMenu(code.code, language: code.language)
        case .table(let table):
            items = [UIAction(title: "Copy Table", image: UIImage(systemName: "doc.on.doc")) { _ in UIPasteboard.general.string = table.plainText }]
        case .drawn:
            if let menu = actions.menu {
                let built = menu(pressedFile(at: location))
                if built == nil && linkRows.isEmpty { return nil }
                return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in Self.leading(linkRows, in: built) }
            }
            guard let message = actions.message else { return nil }
            items = Self.messageMenu(message)
        }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in Self.leading(linkRows, in: UIMenu(children: items)) }
    }

    /// `menu` with `linkRows` as its first group: the menu's own rows stay at its top level, never
    /// folded into a submenu. `menu` itself when there are no link rows.
    static func leading(_ linkRows: [UIMenuElement], in menu: UIMenu?) -> UIMenu {
        guard !linkRows.isEmpty else { return menu ?? UIMenu(children: []) }
        let links = UIMenu(options: .displayInline, children: linkRows)
        guard let menu else { return UIMenu(children: [links]) }
        return menu.replacingChildren([links] + menu.children)
    }

    /// A link's long-press rows: Open Link, then Copy Link, which copies its address.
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

    /// An answer block's long-press menu: the whole message, copied, selected from or shared
    /// (the SwiftUI blocks' text selection becomes Select Text, as on a prompt).
    static func messageMenu(_ message: @escaping () -> String) -> [UIMenuElement] {
        [
            UIAction(title: "Copy", image: UIImage(systemName: "doc.on.doc")) { _ in UIPasteboard.general.string = message() },
            UIAction(title: "Select Text", image: UIImage(systemName: "selection.pin.in.out"), identifier: ChatSelectText.actionID) { _ in
                ChatSelectText.present(message())
            },
            UIAction(title: "Share", image: UIImage(systemName: "square.and.arrow.up")) { _ in ChatShare.present(message()) },
        ]
    }

    /// A code block's long-press menu: the code copied, as Markdown, selected from or shared.
    static func codeMenu(_ code: String, language: String? = nil) -> [UIMenuElement] {
        [
            UIAction(title: "Copy", image: UIImage(systemName: "doc.on.doc")) { _ in UIPasteboard.general.string = code },
            UIAction(title: "Copy as Markdown", image: UIImage(systemName: "text.document")) { _ in
                UIPasteboard.general.string = "```\(language ?? "")\n\(code)\n```"
            },
            UIAction(title: "Select Text", image: UIImage(systemName: "selection.pin.in.out"), identifier: ChatSelectText.actionID) { _ in
                ChatSelectText.present(code)
            },
            UIAction(title: "Share", image: UIImage(systemName: "square.and.arrow.up")) { _ in ChatShare.present(code) },
        ]
    }
}

/// `CodeCard` in UIKit: the code background, a 0.5 pt border and 20 pt continuous corners, a
/// 40 pt header with the language and a copy button, the code in a horizontal scroll area
/// with a trailing fade while more is off screen, and "Show all N lines" over a fade when capped.
@MainActor
final class ChatCodeCardView: UIView, UIScrollViewDelegate {
    private let glyph = UIImageView()
    private let title = UILabel()
    private let copy = UIButton(type: .system)
    private let scroll = UIScrollView()
    private let body = UILabel()
    private let fade = CAGradientLayer()
    /// Capped: the code fades out above "Show all" through this mask on its clip view (a fill
    /// fade would paint a band over the Mac's picture).
    private let capMask = CAGradientLayer()
    private let scrollClip = UIView()
    private let capView = UIView()
    private let showAll = UIButton(type: .system)
    private var code = ""
    private var capped = false
    private var showAllAction: () -> Void = {}
    private var copiedReset: Task<Void, Never>?

    override init(frame: CGRect) {
        super.init(frame: frame)
        // The card level (design/chat-surfaces.md): the theme's ink over the page, so the Mac's
        // picture shows through; never an opaque code box.
        backgroundColor = CmuxMobileContentSurface.fill(.card)
        layer.cornerRadius = 20
        layer.cornerCurve = .continuous
        layer.borderWidth = 1 / max(traitCollection.displayScale, 1)
        clipsToBounds = true
        glyph.tintColor = .secondaryLabel
        glyph.contentMode = .center
        title.lineBreakMode = .byTruncatingMiddle
        copy.tintColor = .secondaryLabel
        copy.addTarget(self, action: #selector(copyCode), for: .touchUpInside)
        copy.accessibilityLabel = "Copy code"
        scroll.showsHorizontalScrollIndicator = false
        scroll.showsVerticalScrollIndicator = false
        scroll.alwaysBounceVertical = false
        scroll.delegate = self
        body.numberOfLines = 0
        body.lineBreakStrategy = ChatNativeLayout.labelLineBreakStrategy
        body.layer.drawsAsynchronously = true
        scroll.addSubview(body)
        fade.startPoint = CGPoint(x: 0, y: 0.5)
        fade.endPoint = CGPoint(x: 1, y: 0.5)
        scroll.layer.mask = fade
        scrollClip.addSubview(scroll)
        showAll.addTarget(self, action: #selector(showAllTapped), for: .touchUpInside)
        capView.addSubview(showAll)
        for view in [glyph, title, copy, scrollClip, capView] as [UIView] { addSubview(view) }
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) { (view: ChatCodeCardView, _: UITraitCollection) in view.updateColors() }
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func apply(_ layout: ChatNativeLayout.Code, showAll action: @escaping () -> Void) {
        code = layout.code
        capped = layout.capped
        showAllAction = action
        let metrics = UIImage.SymbolConfiguration(pointSize: 13)
        glyph.image = UIImage(systemName: layout.symbol, withConfiguration: metrics)
        title.attributedText = layout.title
        setCopied(false)
        body.attributedText = layout.body
        body.frame = CGRect(x: 16, y: 4, width: layout.bodySize.width, height: layout.bodySize.height)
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
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = bounds.width
        let titleHeight = ceil(title.font?.lineHeight ?? 18)
        glyph.frame = CGRect(x: 16, y: 0, width: 16, height: 40)
        let titleWidth = min(title.intrinsicContentSize.width, width - 16 - 22 - 44)
        title.frame = CGRect(x: 16 + 16 + 6, y: (40 - titleHeight) / 2, width: max(titleWidth, 0), height: titleHeight)
        copy.frame = CGRect(x: width - 8 - 38, y: -2, width: 44, height: 44)
        scrollClip.frame = CGRect(x: 0, y: 40, width: width, height: bounds.height - 40)
        scroll.frame = scrollClip.bounds
        if !capped, scroll.contentSize.width <= width { scroll.contentSize.width = width }
        capView.frame = CGRect(x: 0, y: bounds.height - 88, width: width, height: 88)
        if capped, scrollClip.bounds.height > 88 {
            let height = scrollClip.bounds.height
            capMask.frame = scrollClip.bounds
            // Mask alpha only: opaque down to the fade, clear from "Show all" down.
            capMask.colors = [UIColor.black.cgColor, UIColor.black.cgColor, UIColor.clear.cgColor, UIColor.clear.cgColor]
            capMask.locations = [0, NSNumber(value: Double((height - 88) / height)), NSNumber(value: Double((height - 40) / height)), 1]
            scrollClip.layer.mask = capMask
        } else {
            scrollClip.layer.mask = nil
        }
        showAll.frame = CGRect(x: 0, y: 48, width: width, height: 40)
        updateFade()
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
        layer.borderColor = CmuxMobileContentSurface.line(.card).resolvedColor(with: traitCollection).cgColor
    }

    private func setCopied(_ copied: Bool) {
        let image = UIImage(systemName: copied ? "checkmark" : "doc.on.doc", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15))
        copy.setImage(image, for: .normal)
        copy.accessibilityLabel = copied ? "Copied" : "Copy code"
    }

    @objc private func copyCode() {
        UIPasteboard.general.string = code
        setCopied(true)
        UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.7)
        copiedReset?.cancel()
        copiedReset = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            self?.setCopied(false)
        }
    }

    @objc private func showAllTapped() { showAllAction() }

    /// The code's label and its scroll area under `point` (in the card), for a hold to select in.
    func selectableText(at point: CGPoint) -> (label: UILabel, container: UIView)? {
        let local = convert(point, to: scroll)
        guard scroll.frame.contains(point), body.frame.contains(local), (body.attributedText?.length ?? 0) > 0 else { return nil }
        return (body, scroll)
    }
}

/// `MarkdownTableView` in UIKit: the grid in a horizontal scroll area with a trailing fade,
/// centered when narrower than the row, scrolling sideways in its own box when wider (Leo
/// 2026-11-22: "i dont know why we dont simply center tables in our agent chats.").
@MainActor
final class ChatTableView: UIScrollView, UIScrollViewDelegate {
    private var labels: [UILabel] = []
    private var rules: [UIView] = []
    private let fade = CAGradientLayer()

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
            if label.bounds.contains(inLabel), let url = NativeMarkdownView.link(in: label, at: inLabel) { return url }
        }
        return nil
    }

    /// The cell's label under `point` (in the table's coordinates) with text, for a hold to select in.
    func selectableLabel(at point: CGPoint) -> UILabel? {
        labels.first { !$0.isHidden && $0.frame.contains(point) && ($0.attributedText?.length ?? 0) > 0 }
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
        contentInset = .zero
        contentOffset = .zero
        centerIfNarrow()
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        centerIfNarrow()
        updateFade()
    }

    /// A grid narrower than the row: an even inset on its leading side centers it (and it does not
    /// scroll); a wider one keeps no inset and scrolls from its leading edge.
    private func centerIfNarrow() {
        let slack = max(0, ((bounds.width - contentSize.width) / 2).rounded(.down))
        guard contentInset.left != slack else { return }
        contentInset = UIEdgeInsets(top: 0, left: slack, bottom: 0, right: 0)
        contentOffset = CGPoint(x: -slack, y: 0)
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
