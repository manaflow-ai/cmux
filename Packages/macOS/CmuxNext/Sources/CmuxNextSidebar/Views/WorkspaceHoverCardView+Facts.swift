import AppKit
import CmuxNextDesign

extension WorkspaceHoverCardView {
    /// Every text an embedded view shows, by its accessibility (a SwiftUI scene has no labels).
    /// Depth first, a parent before its children, children in order. An explicit stack, not a
    /// recursive local function: Swift 6.3.3's SendNonSendable pass crashed now and then on the
    /// local function's capture of the result (Release compile, CmuxNextSidebar).
    static func texts(in view: NSView) -> [String] {
        var out: [String] = []
        var pending: [Any] = [view]
        while let element = pending.popLast() {
            guard let object = element as? any NSAccessibilityProtocol else { continue }
            if let role = object.accessibilityRole(), role == .staticText,
               let value = object.accessibilityValue() as? String ?? object.accessibilityLabel(), !value.isEmpty {
                out.append(value)
            }
            // Reversed, so the first child pops first.
            pending.append(contentsOf: (object.accessibilityChildren() ?? []).reversed())
        }
        return out
    }

    /// Where a one-line fact cuts: a path or a branch in the middle (its end says which), a pull
    /// request at its tail ("#22231 Share one hover…": the number and the title's start read).
    static func truncation(_ fact: WorkspaceHoverCardContent.Fact) -> NSLineBreakMode {
        fact.kind == "pullRequest" ? .byTruncatingTail : .byTruncatingMiddle
    }

    /// A status entry's own icon: its stored image, its SF Symbol or its emoji; nil for none (or
    /// an asset not read yet), so the fact's icon draws.
    static func ownImage(_ fact: WorkspaceHoverCardContent.Fact) -> NSImage? {
        let size = NSSize(width: HoverCardRowView.iconSize, height: HoverCardRowView.iconSize)
        if let image = fact.image { return NSImage(cgImage: image.image, size: size) }
        guard let mark = fact.mark, !mark.isEmpty else { return nil }
        if let symbol = NSImage(systemSymbolName: mark, accessibilityDescription: nil) { return symbol }
        guard !mark.unicodeScalars.allSatisfy(\.isASCII) else { return nil }
        return NSImage(size: size, flipped: false) { rect in
            (mark as NSString).draw(in: rect, withAttributes: [.font: Typography.system(size: rect.height * 0.8)])
            return true
        }
    }

}

/// Sizing, height capping and fold-hold behavior for `WorkspaceHoverCardView`'s Show/Hide details.
extension WorkspaceHoverCardView {
    /// Minimum vertical height reserved for details below a collapsed card before a bottom-edge card
    /// lifts slightly so the user still gets a usable scrollable details viewport.
    static let minDetailsScrollHeight: CGFloat = 48
    /// Scrollable details height used when a card is already resting against the bottom edge of the
    /// window/screen with less than `minDetailsScrollHeight` of space below it.
    static let bottomEdgeDetailsHeight: CGFloat = 96

    /// The card's unconstrained fitting size laid out for `expanded` (the details state), with the state it is in kept:
    /// a measure of the other state lays the rows out for it, measures, and puts them back, with no layout pass between.
    func measure(expanded: Bool) -> CGSize {
        selfMeasures += 1
        let previousMax = detailsContainer?.maxHeight
        if expanded, let detailsContainer {
            detailsContainer.applyMaxHeight(nil)
        }
        let needsSwitch = expanded != showsDetails || expanded != detailsExpanded
        let size: CGSize
        let measuredDetailsHeight: CGFloat
        if needsSwitch {
            measuringDetails = expanded
            updateDetailsVisibility()
            size = fittingSize
            measuredDetailsHeight = detailsContainer?.isHidden == false ? (detailsContainer?.naturalSize.height ?? 0) : 0
            measuringDetails = nil
            updateDetailsVisibility()
        } else {
            if expanded, let detailsContainer, !detailsContainer.isHidden, !detailsMeasured {
                _ = detailsContainer.measureNaturalSize(maxWidth: width - 2 * Self.padding)
                detailsMeasured = true
            }
            size = fittingSize
            measuredDetailsHeight = detailsContainer?.isHidden == false ? (detailsContainer?.naturalSize.height ?? 0) : 0
        }
        if expanded, let detailsContainer {
            cachedNonDetailsExpandedHeight = max(0, size.height - measuredDetailsHeight)
            if !detailsExpanded && !holdingFold {
                detailsContainer.applyMaxHeight(nil)
            } else if let previousMax {
                detailsContainer.applyMaxHeight(previousMax)
            }
        }
        return size
    }
}

/// Hide details folds the card over its detail rows: they stay laid out, fading out, while the card's edge
/// folds up to the toggle, and go when the fold ends (msg 38370: the rows went at once and an empty card
/// folded after them).
extension WorkspaceHoverCardView: HoverCardFoldingBody {
    func holdLayoutWhileFolding() -> Bool {
        guard foldPending, !detailsExpanded else { return false }
        foldPending = false
        if !holdingFold {
            holdingFold = true
            updateDetailsVisibility()
        }
        fadeDetails(in: false)
        return true
    }

    func endFoldHold() {
        guard holdingFold else { return }
        holdingFold = false
        detailsContainer?.applyMaxHeight(nil)
        detailsContainer?.scrollToTop()
        updateDetailsVisibility()
        restoreDetailsOpacity()
    }
}

/// The card's own size for the details state it is in: a Show details or Hide details press resizes the card without a
/// measure (a temporary layout engine, most of the press's main-thread work), from sizes measured while it rested.
/// A card that shows the user's own view measures each time (that view sizes itself).
extension WorkspaceHoverCardView: HoverCardSizeReporting {
    var reportedFittingSize: CGSize? {
        guard customView == nil, customError.stringValue.isEmpty else { return nil }
        let base: CGSize
        if let size = sizeCache[detailsExpanded] {
            base = size
        } else {
            base = measure(expanded: detailsExpanded)
            sizeCache[detailsExpanded] = base
        }
        return cappedSize(from: base, expanded: detailsExpanded)
    }

    func prepareSizes() {
        guard customView == nil, customError.stringValue.isEmpty else { return }
        for expanded in [detailsExpanded, !detailsExpanded] where sizeCache[expanded] == nil {
            // The other state only when the card can change to it (it has Show details).
            if expanded != detailsExpanded, detailsToggle.isHidden { continue }
            sizeCache[expanded] = measure(expanded: expanded)
        }
    }

    func setMaxCardHeight(_ maxHeight: CGFloat?, roomHeight: CGFloat?) {
        maxCardHeight = maxHeight
        maxRoomHeight = roomHeight
    }

    /// Bounds an expanded card's height to `maxCardHeight` by capping `detailsContainer` so details
    /// scroll inside instead of forcing the panel to jump upward.
    private func cappedSize(from base: CGSize, expanded: Bool) -> CGSize {
        guard expanded, let detailsContainer, !detailsContainer.isHidden else {
            if !holdingFold { detailsContainer?.applyMaxHeight(nil) }
            return base
        }
        guard let limit = maxCardHeight, base.height > limit + 0.5 else {
            detailsContainer.applyMaxHeight(nil)
            return base
        }
        let naturalDetails = detailsContainer.naturalSize.height
        let nonDetails = cachedNonDetailsExpandedHeight ?? max(0, base.height - naturalDetails)
        let availableForDetails = limit - nonDetails
        let targetDetails: CGFloat
        if availableForDetails >= Self.minDetailsScrollHeight {
            targetDetails = floor(availableForDetails)
        } else {
            let maxInRoom = maxRoomHeight.map { max(0, floor($0 - nonDetails)) } ?? Self.bottomEdgeDetailsHeight
            targetDetails = min(naturalDetails, min(Self.bottomEdgeDetailsHeight, maxInRoom))
        }
        let cappedDetails = min(naturalDetails, max(0, targetDetails))
        detailsContainer.applyMaxHeight(cappedDetails)
        return CGSize(width: base.width, height: nonDetails + cappedDetails)
    }
}

/// The start of the card window's next frame, for a press of Show details or Hide details
/// (``WorkspaceHoverCardView/runPendingDetailsPresses()``): one step, then rest.
final class DetailsPressFrame: MotionAnimating {
    weak var card: WorkspaceHoverCardView?
    init(card: WorkspaceHoverCardView) { self.card = card }
    func motionStep(_ dt: Double) -> Bool {
        card?.runPendingDetailsPresses()
        return false
    }
    func motionSettle() { card?.runPendingDetailsPresses() }
}

/// Scrollable host for the workspace hover card's expanded details section (`.afterTitle`). When the
/// expanded details exceed the vertical room below the card's pinned top edge, `maxHeight` caps this
/// container so the card expands downward without jumping upward and scrolls its details cleanly.
@MainActor
final class WorkspaceHoverCardDetailsContainer: NSView {
    let scrollView = OverlayScrollView()
    private final class FlippedDocumentView: NSView { override var isFlipped: Bool { true } }
    private let document = FlippedDocumentView()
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
