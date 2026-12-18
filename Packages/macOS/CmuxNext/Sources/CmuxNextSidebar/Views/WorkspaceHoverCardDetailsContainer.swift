import AppKit
import CmuxNextDesign
/// Scrollable host for the workspace hover card's expanded details section (`.afterTitle`). When the
/// expanded details exceed the vertical room below the card's pinned top edge, `maxHeight` caps this
/// container so the card expands downward without jumping upward and scrolls its details cleanly.
@MainActor
final class WorkspaceHoverCardDetailsContainer: NSView {
    let scrollView = OverlayScrollView()
    private let document = FlippedDetailsDocumentView()
    let stack: NSStackView
    private var stackWidthConstraint: NSLayoutConstraint?
    private var heightConstraint: NSLayoutConstraint?
    private(set) var naturalSize: CGSize = .zero
    private(set) var maxHeight: CGFloat?

    override var isFlipped: Bool { true }

    var shownHeight: CGFloat {
        guard let maxHeight else { return naturalSize.height }
        return min(naturalSize.height, maxHeight)
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: naturalSize.width, height: shownHeight)
    }

    init(views: [NSView]) {
        stack = NSStackView(views: views)
        super.init(frame: .zero)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = HoverCardStyle.shared.rowGap
        stack.translatesAutoresizingMaskIntoConstraints = false

        scrollView.documentView = document
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = false
        scrollView.verticalScrollElasticity = .none
        SystemScrollers.followThin(scrollView)
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scrollView)

        document.addSubview(stack)
        let height = heightAnchor.constraint(equalToConstant: 0)
        heightConstraint = height
        let stackWidth = stack.widthAnchor.constraint(lessThanOrEqualToConstant: WorkspaceHoverCardView.cardWidth)
        stackWidthConstraint = stackWidth
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            height,
            stack.topAnchor.constraint(equalTo: document.topAnchor),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            stackWidth,
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @discardableResult
    func measureNaturalSize(maxWidth: CGFloat) -> CGSize {
        stackWidthConstraint?.constant = max(0, maxWidth)
        let size = stack.fittingSize
        naturalSize = CGSize(width: ceil(size.width), height: ceil(size.height))
        applyShownHeight()
        return naturalSize
    }

    func applyMaxHeight(_ limit: CGFloat?) {
        maxHeight = limit
        applyShownHeight()
    }

    private func applyShownHeight() {
        let shown = shownHeight
        if heightConstraint?.constant != shown {
            heightConstraint?.constant = shown
            invalidateIntrinsicContentSize()
            needsLayout = true
        }
        let scrolls = naturalSize.height > shown + 0.5
        if scrollView.hasVerticalScroller != scrolls {
            scrollView.hasVerticalScroller = scrolls
        }
    }

    func scrollToTop() {
        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    override func layout() {
        super.layout()
        let width = bounds.width
        let height = bounds.height
        let scrolls = naturalSize.height > height + 0.5
        if scrollView.hasVerticalScroller != scrolls { scrollView.hasVerticalScroller = scrolls }
        let contentWidth = NSScrollView.contentSize(
            forFrameSize: NSSize(width: width, height: height),
            horizontalScrollerClass: nil,
            verticalScrollerClass: scrolls ? NSScroller.self : nil,
            borderType: scrollView.borderType,
            controlSize: .regular,
            scrollerStyle: scrollView.scrollerStyle
        ).width
        document.frame = CGRect(x: 0, y: 0, width: max(0, contentWidth), height: naturalSize.height)
        document.layoutSubtreeIfNeeded()
    }
}

private final class FlippedDetailsDocumentView: NSView {
    override var isFlipped: Bool { true }
}
