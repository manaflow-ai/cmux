import AppKit
import CmuxNextDesign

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
