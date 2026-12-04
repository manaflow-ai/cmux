#if os(iOS)
import CmuxMobileDesign
import CmuxMobileMarkdown
import SwiftUI
import UIKit

/// Which node draws a row: one recycling pool per kind.
enum BNodeKind: Hashable {
    /// Text, symbols and boxes as tiles of pixels drawn off the main thread.
    case drawn
    /// A code card (`ChatCodeCardView`).
    case code
    /// A table (`ChatTableView`).
    case table
    /// A SwiftUI row (`ChatRowView`), one pool per hosted reuse key.
    case hosted(String)
}

/// A transcript row on screen in engine B: a plain view the list places by hand (`BListView`) and
/// recycles between rows of its kind.
@MainActor
class BRowNode: UIView {
    let kind: BNodeKind
    /// The row shown (nil: in the pool).
    var rowID: String?
    /// What the node last drew for its row (`BTranscriptList.token`): a new token binds it again.
    var token: Int?
    private var markView: UIView?

    init(kind: BNodeKind) {
        self.kind = kind
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The node shows something for its row (a drawn node: its pixels have landed).
    var hasContents: Bool { true }

    /// Find in Chat's mark on the row that holds the current match: a tinted rounded rectangle
    /// reaching 6 pt past the row's 20 pt margins (as `UICollectionViewCell.setFindMarked`).
    func setFindMarked(_ marked: Bool) {
        if marked {
            let mark = markView ?? {
                let view = UIView()
                view.backgroundColor = UIColor.systemYellow.withAlphaComponent(0.28)
                view.layer.cornerRadius = 12
                view.layer.cornerCurve = .continuous
                view.isUserInteractionEnabled = false
                view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                // Under everything the row draws (a drawn row's tiles too).
                view.layer.zPosition = -1
                insertSubview(view, at: 0)
                markView = view
                return view
            }()
            mark.frame = bounds.inset(by: UIEdgeInsets(top: -6, left: 14, bottom: -6, right: 14))
            mark.isHidden = false
        } else {
            markView?.isHidden = true
        }
        markSelected(marked)
    }

    /// VoiceOver hears the current match as selected.
    func markSelected(_ marked: Bool) {
        for case let element as NSObject in accessibilityElements ?? [] where !element.accessibilityTraits.contains(.button) {
            if marked { element.accessibilityTraits.insert(.selected) } else { element.accessibilityTraits.remove(.selected) }
        }
    }

    func prepareForReuse() {
        rowID = nil
        token = nil
        alpha = 1
        clipsToBounds = false
        setFindMarked(false)
    }
}

/// A tile of a drawn row: no implicit animation of its contents or frame.
private final class BTileLayer: CALayer {
    override func action(forKey event: String) -> (any CAAction)? { nil }
}

/// A native row drawn as pixels (`BRaster`): its text runs, symbols and boxes are tiles of bitmaps made
/// off the main thread, so showing it costs a `contents` assignment. Diff lines that scroll sideways
/// stay live views over the tiles. Taps, links, the long-press menu and VoiceOver work from the layout's
/// geometry, as `ChatNativeRowCell` does with its views.
@MainActor
final class BDrawnNode: BRowNode, UIContextMenuInteractionDelegate {
    static let margin: CGFloat = 20
    private(set) var layout: ChatNativeLayout?
    private var drawn = ChatNativeLayout.Drawn()
    private var actions = ChatNativeActions()
    private var request: BRasterRequest?
    private var tiles: [BTileLayer] = []
    private var scrollers: [ChatLineScroller] = []
    private var moreButton: UIButton?
    private var hits: [ChatNativeLayout.HitArea] = []
    private(set) var raster: BRaster?
    private var copiedReset: Task<Void, Never>?
    private var elements: [Any]?
    private var marked = false

    init() {
        super.init(kind: .drawn)
        addInteraction(UIContextMenuInteraction(delegate: self))
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        tap.cancelsTouchesInView = false
        addGestureRecognizer(tap)
    }

    override var hasContents: Bool { raster != nil || layout == nil }

    /// The row's layout, its actions and, once drawn, its pixels.
    func apply(_ layout: ChatNativeLayout, actions: ChatNativeActions, raster: BRaster?, request: BRasterRequest?) {
        guard case .drawn(let drawn) = layout.content else { return }
        self.layout = layout
        self.drawn = drawn
        self.actions = actions
        self.request = request
        copiedReset?.cancel()
        let margin = Self.margin
        hits = drawn.hits.map { area in
            var area = area
            area.frame = area.frame.offsetBy(dx: margin, dy: 0)
            return area
        }
        var used = 0
        for scroller in drawn.scrollers {
            let view: ChatLineScroller
            if used < scrollers.count {
                view = scrollers[used]
            } else {
                view = ChatLineScroller()
                addSubview(view)
                scrollers.append(view)
            }
            used += 1
            view.frame = scroller.frame.offsetBy(dx: margin, dy: 0)
            view.apply(scroller)
            view.isHidden = false
        }
        for index in used..<scrollers.count { scrollers[index].isHidden = true }
        if let frame = drawn.menuButton, let more = actions.moreMenu {
            let button = moreButton ?? {
                let button = UIButton(type: .custom)
                button.showsMenuAsPrimaryAction = true
                button.accessibilityLabel = "More"
                button.accessibilityTraits = .button
                addSubview(button)
                moreButton = button
                return button
            }()
            button.frame = frame.offsetBy(dx: margin, dy: 0)
            button.menu = UIMenu(children: [UIDeferredMenuElement.uncached { completion in completion(more().children) }])
            button.isHidden = false
        } else {
            moreButton?.isHidden = true
        }
        elements = nil
        show(raster)
    }

    /// Hands the pixels to the tiles (no drawing here).
    func show(_ raster: BRaster?) {
        self.raster = raster
        let count = raster?.tiles.count ?? 0
        while tiles.count < count {
            let tile = BTileLayer()
            tile.contentsGravity = .topLeft
            tile.isOpaque = false
            layer.insertSublayer(tile, at: 0)
            tiles.append(tile)
        }
        for (index, tile) in tiles.enumerated() {
            if let raster, index < count {
                let source = raster.tiles[index]
                tile.contentsScale = raster.scale
                tile.contents = source.image
                tile.frame = source.rect
                tile.isHidden = false
            } else {
                tile.contents = nil
                tile.isHidden = true
            }
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        copiedReset?.cancel()
        layout = nil
        raster = nil
        elements = nil
        for tile in tiles {
            tile.contents = nil
            tile.isHidden = true
        }
    }

    // MARK: Taps

    @objc private func tapped(_ tap: UITapGestureRecognizer) {
        let location = tap.location(in: self)
        if let match = hits.last(where: { $0.frame.contains(location) }) {
            perform(match.hit)
            return
        }
        if let url = link(at: location) { actions.openLink(url) }
    }

    func link(at location: CGPoint) -> URL? {
        for text in drawn.texts {
            let frame = text.frame.offsetBy(dx: Self.margin, dy: 0)
            guard frame.contains(location) else { continue }
            let point = CGPoint(x: location.x - frame.minX, y: location.y - frame.minY)
            if let url = BRasterizer.link(in: text.text, frame: CGRect(origin: .zero, size: frame.size), at: point) { return url }
        }
        return nil
    }

    func perform(_ hit: ChatNativeLayout.Hit) {
        if case .copyAnswer(let index) = hit, let layout, var request {
            // The copy symbol turns into a checkmark for a moment: this row drawn again with it.
            let shown = raster
            request.symbolOverrides[index] = "checkmark"
            if case .drawn(let drawn) = layout.content, let copied = BRasterizer.render(drawn, height: layout.height, request: request) {
                show(copied)
            }
            UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.7)
            UIAccessibility.post(notification: .announcement, argument: "Copied")
            copiedReset?.cancel()
            copiedReset = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(1.5))
                guard !Task.isCancelled, let self, self.layout != nil else { return }
                self.show(shown)
            }
        }
        actions.hit(hit)
    }

    private func pressedFile(at location: CGPoint) -> String? {
        var file: String?
        for area in hits where area.frame.minY <= location.y {
            if case .openDiff(let id) = area.hit { file = id }
        }
        return file
    }

    // MARK: Menu

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        guard layout != nil else { return nil }
        let linkRows = link(at: location).map { url in ChatNativeRowCell.linkMenu(url) { [weak self] in self?.actions.openLink($0) } } ?? []
        if let menu = actions.menu {
            let built = menu(pressedFile(at: location))
            if built == nil && linkRows.isEmpty { return nil }
            return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in ChatNativeRowCell.leading(linkRows, in: built) }
        }
        guard let message = actions.message else {
            if linkRows.isEmpty { return nil }
            return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in ChatNativeRowCell.leading(linkRows, in: nil) }
        }
        let items = ChatNativeRowCell.messageMenu(message)
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in
            ChatNativeRowCell.leading(linkRows, in: UIMenu(children: items))
        }
    }

    // MARK: Accessibility

    /// Built when an assistive technology asks, not per bind: each text run not covered by a tap
    /// region (its links as custom actions), each tap region as a button, the diff lines and More.
    override var accessibilityElements: [Any]? {
        get {
            if let elements { return elements }
            let built = accessibilityTree()
            elements = built
            return built
        }
        set { elements = newValue }
    }

    /// The text elements take `.selected` when next built (never built here: a bind stays cheap).
    override func markSelected(_ marked: Bool) {
        guard marked != self.marked else { return }
        self.marked = marked
        elements = nil
    }

    private func accessibilityTree() -> [Any] {
        guard layout != nil else { return [] }
        var items: [(frame: CGRect, element: Any)] = []
        for scroller in scrollers where !scroller.isHidden { items.append((scroller.frame, scroller)) }
        for text in drawn.texts {
            let frame = text.frame.offsetBy(dx: Self.margin, dy: 0)
            let string = text.text.string
            let covered = ChatNativeRowCell.isListMarker(string) || hits.contains { $0.frame.contains(CGPoint(x: frame.midX, y: frame.midY)) }
            guard !covered, !string.isEmpty else { continue }
            let element = UIAccessibilityElement(accessibilityContainer: self)
            element.accessibilityFrameInContainerSpace = frame
            element.accessibilityLabel = string
            let links = linkActions(text.text)
            element.accessibilityCustomActions = links
            element.accessibilityTraits = links == nil ? .staticText : [.staticText, .link]
            if text.isHeader { element.accessibilityTraits.insert(.header) }
            if marked { element.accessibilityTraits.insert(.selected) }
            items.append((frame, element))
        }
        for (index, area) in hits.enumerated() {
            let element = ChatHitElement(accessibilityContainer: self)
            element.accessibilityFrameInContainerSpace = area.frame
            var label = area.label
            if let file = area.file, actions.viewed.contains(file) { label += ", viewed" }
            element.accessibilityLabel = label
            element.accessibilityTraits = .button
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

    private func linkActions(_ text: NSAttributedString) -> [UIAccessibilityCustomAction]? {
        guard text.length > 0 else { return nil }
        var result: [UIAccessibilityCustomAction] = []
        text.enumerateAttribute(NativeMarkdownLayout.linkKey, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            guard let url = value as? URL else { return }
            let name = (text.string as NSString).substring(with: range).trimmingCharacters(in: .whitespaces)
            result.append(UIAccessibilityCustomAction(name: "Open \(name)") { [weak self] _ in
                self?.actions.openLink(url)
                return true
            })
        }
        return result.isEmpty ? nil : result
    }
}

/// A native code card: `ChatCodeCardView` and the code's long-press menu.
@MainActor
final class BCodeNode: BRowNode, UIContextMenuInteractionDelegate {
    private let card = ChatCodeCardView()
    private var code: ChatNativeLayout.Code?

    init() {
        super.init(kind: .code)
        addSubview(card)
        addInteraction(UIContextMenuInteraction(delegate: self))
    }

    func apply(_ code: ChatNativeLayout.Code, showAll: @escaping () -> Void) {
        self.code = code
        card.frame = CGRect(x: BDrawnNode.margin, y: 0, width: max(bounds.width - BDrawnNode.margin * 2, 1), height: code.cardHeight)
        card.apply(code, showAll: showAll)
        accessibilityElements = [card]
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        card.frame.size.width = max(bounds.width - BDrawnNode.margin * 2, 1)
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        guard let code else { return nil }
        let items: [UIMenuElement] = [
            UIAction(title: "Copy", image: UIImage(systemName: "doc.on.doc")) { _ in UIPasteboard.general.string = code.code },
            UIAction(title: "Copy as Markdown", image: UIImage(systemName: "text.document")) { _ in
                UIPasteboard.general.string = "```\(code.language ?? "")\n\(code.code)\n```"
            },
            UIAction(title: "Select Text", image: UIImage(systemName: "selection.pin.in.out")) { _ in ChatSelectText.present(code.code) },
            UIAction(title: "Share", image: UIImage(systemName: "square.and.arrow.up")) { _ in ChatShare.present(code.code) },
        ]
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in UIMenu(children: items) }
    }
}

/// A native table: `ChatTableView` (bleeding to the column's edges) with Copy Table and its links.
@MainActor
final class BTableNode: BRowNode, UIContextMenuInteractionDelegate {
    private let table = ChatTableView()
    private var plainText = ""
    private var openLink: (URL) -> Void = { _ in }

    init() {
        super.init(kind: .table)
        addSubview(table)
        addInteraction(UIContextMenuInteraction(delegate: self))
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        tap.cancelsTouchesInView = false
        addGestureRecognizer(tap)
    }

    func apply(_ layout: ChatNativeLayout.Table, openLink: @escaping (URL) -> Void) {
        plainText = layout.plainText
        self.openLink = openLink
        table.frame = CGRect(x: 0, y: 0, width: max(bounds.width, 1), height: layout.contentSize.height)
        table.apply(layout, inset: BDrawnNode.margin - 8, openLink: openLink)
        accessibilityElements = [table]
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        table.frame.size.width = max(bounds.width, 1)
    }

    @objc private func tapped(_ tap: UITapGestureRecognizer) {
        if let url = table.link(at: tap.location(in: table)) { openLink(url) }
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        let text = plainText
        let open = openLink
        let linkRows = table.link(at: convert(location, to: table)).map { url in ChatNativeRowCell.linkMenu(url) { open($0) } } ?? []
        let copy = UIAction(title: "Copy Table", image: UIImage(systemName: "doc.on.doc")) { _ in UIPasteboard.general.string = text }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in
            ChatNativeRowCell.leading(linkRows, in: UIMenu(children: [copy]))
        }
    }
}

/// A SwiftUI row (`ChatRowView`) in a hosting configuration's content view, the same content and
/// margins as the current engine's cell. It reports its height when SwiftUI changes it (a card that
/// opens, a timer's line), so the list moves the rows under it.
@MainActor
final class BHostedNode: BRowNode {
    private let host = UIView()
    private var content: (any UIView & UIContentView)?
    /// The row's content height changed by itself (SwiftUI): the list re-measures.
    var reported: ((CGFloat) -> Void)?

    init(reuseKey: String) {
        super.init(kind: .hosted(reuseKey))
        host.frame = bounds
        host.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(host)
    }

    func apply(row: ChatRow, context: ChatRowContext, marked: Bool) {
        let keepsState = row.keepsViewState
        let configuration = UIHostingConfiguration {
            ChatRowTop {
                ChatRowView(row: row, context: context)
                    .accessibilityAddTraits(marked ? .isSelected : [])
                    .id(keepsState ? row.id : "reused")
                    .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { [weak self] height in
                        self?.reported?(height)
                    }
            }
        }
        .margins(.horizontal, 20)
        .margins(.vertical, 0)
        if let content, content.supports(configuration) {
            content.configuration = configuration
        } else {
            content?.removeFromSuperview()
            let view = configuration.makeContentView()
            view.translatesAutoresizingMaskIntoConstraints = false
            host.addSubview(view)
            NSLayoutConstraint.activate([
                view.topAnchor.constraint(equalTo: host.topAnchor),
                view.leadingAnchor.constraint(equalTo: host.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: host.trailingAnchor),
                view.bottomAnchor.constraint(equalTo: host.bottomAnchor),
            ])
            content = view
        }
    }

    /// The row's height at `width`, as the current engine's cell measures it.
    func measure(width: CGFloat) -> CGFloat {
        if abs(bounds.width - width) > 0.5 { bounds.size.width = width }
        host.setNeedsLayout()
        host.layoutIfNeeded()
        let size = host.systemLayoutSizeFitting(CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
                                                withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel)
        return max(1, ceil(size.height))
    }

    /// Rows are never inset by the window's safe area (as `ChatRowCell`).
    override var safeAreaInsets: UIEdgeInsets {
        let insets = super.safeAreaInsets
        return UIEdgeInsets(top: 0, left: insets.left, bottom: 0, right: insets.right)
    }
}

#endif
