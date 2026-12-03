#if canImport(UIKit)
import CmuxConversationCore
import CmuxConversationGeometry
import UIKit

/// The newest-rows state of the transcript, as PagedList's `PagedListNewest` reads it: how many
/// message rows arrived below a reader away from the newest message, whether the reader is away,
/// and the jump back. The host draws its indicator from it in ``ConversationViewController/newestIndicatorContainer``.
public struct ConversationNewestState: Equatable {
    /// Message rows that arrived below the reader since they left the newest message.
    public var unseen: Int
    /// The reader is away from the newest message (more than half a screen; back within a quarter).
    public var isAway: Bool

    /// A state with `unseen` arrivals, the reader away from the newest message or not.
    public init(unseen: Int, isAway: Bool) {
        self.unseen = unseen
        self.isAway = isAway
    }
}

/// The transcript's memory cap and newest-rows indicator, PagedList's rules on the transcript's
/// own layout (the agent chat's list keeps its custom layout the same way):
///
/// - **Memory cap (MEM-CAP).** The window of messages held stays near
///   `ConversationStore.windowTrimThreshold` wherever the reader is. Resting at the newest message
///   it drops history above (`trimHistoryIfResting`, as before). Resting far up, it leaves the
///   messages more than `windowKeepBelow` below the reader in the device's history
///   (`ConversationStore.trimNewer`); resting low in such a window, it drops the history more than
///   `windowKeepBelow` above the reader. The reader's rows never move: a trim is a reset whose
///   anchor restore keeps the bubble being read where it was.
/// - **Paging toward the newest.** A window that left the newest messages reads them back from the
///   device as the reader nears its bottom (`maybeLoadNewer`, the same four screens ahead as older
///   history), and the last page joins the newest again.
/// - **Newest-rows indicator.** Rows that arrive below a reader away from the newest message (more
///   than half a screen; back within a quarter, PagedList's hysteresis) land out of view and count;
///   the indicator's jump goes to the newest message (at once with Reduce Motion).
extension ConversationViewController {
    /// Away from the newest message beyond this many screens; back within `newestBackWithin`.
    static let newestAwayBeyond: CGFloat = 0.5
    static let newestBackWithin: CGFloat = 0.25

    func installNewestIndicator() {
        let container = newestIndicatorContainer
        container.translatesAutoresizingMaskIntoConstraints = false
        container.backgroundColor = .clear
        container.isUserInteractionEnabled = false
        container.accessibilityIdentifier = "conversation.newest"
        view.insertSubview(container, belowSubview: header)
        NSLayoutConstraint.activate([
            container.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -8),
            container.bottomAnchor.constraint(equalTo: composerContainer.topAnchor, constant: -4),
            container.widthAnchor.constraint(greaterThanOrEqualToConstant: 1),
            container.heightAnchor.constraint(greaterThanOrEqualToConstant: 1),
        ])
    }

    /// The newest-rows state now: recomputed on every scroll step and update.
    func updateNewest() {
        guard hasPositionedInitially else { return }
        let viewport = max(1, collectionView.bounds.height)
        let fromBottom = bottomOffset.y - collectionView.contentOffset.y
        if store.isDetached {
            newestIsAway = true
        } else if newestIsAway {
            newestIsAway = fromBottom > viewport * Self.newestBackWithin
        } else {
            newestIsAway = fromBottom > viewport * Self.newestAwayBeyond
        }
        // A window that joined the newest again: what arrived below it is now rows below the reader.
        if !store.isDetached, lastStoreArrivals > 0 { newestUnseen += lastStoreArrivals }
        lastStoreArrivals = store.isDetached ? store.newestArrivals : 0
        if !newestIsAway { newestUnseen = 0 }
        let state = ConversationNewestState(unseen: newestUnseen + lastStoreArrivals, isAway: newestIsAway)
        #if DEBUG
        // UI tests read the window's size and the pill's state off the transcript.
        collectionView.accessibilityValue = "held=\(store.messages.count) detached=\(store.isDetached) unseen=\(state.unseen) away=\(state.isAway)"
        #endif
        newestIndicatorContainer.isUserInteractionEnabled = state.isAway
        guard state != lastNewestState else { return }
        lastNewestState = state
        onNewestChange?(state)
    }

    /// The indicator's jump: to the newest message, the window first brought back to it when it
    /// left it on the device.
    public func jumpToNewest() {
        newestUnseen = 0
        lastStoreArrivals = 0
        isPinnedToBottom = true
        if store.isDetached {
            // The reset lands the newest rows; the reader goes to them without motion through
            // unloaded history, as a send from far up does.
            store.showNewest()
            collectionView.layoutIfNeeded()
            UIView.performWithoutAnimation {
                collectionView.setContentOffset(bottomOffset, animated: false)
            }
        } else {
            collectionView.setContentOffset(bottomOffset, animated: !UIView.reducesMotion)
        }
        updateNewest()
    }

    /// Reads the page below a window that left the newest messages, four screens ahead of its
    /// bottom (the fling's resting place when given), as older history is read above.
    func maybeLoadNewer(targetOffsetY: CGFloat? = nil) {
        guard hasPositionedInitially, store.isDetached else { return }
        let toBottom = bottomOffset.y - (targetOffsetY ?? collectionView.contentOffset.y)
        if ConversationHistoryPrefetch.decision(distanceFromTop: max(0, toBottom), viewport: collectionView.bounds.height) == .load {
            store.loadNewer()
        }
    }

    /// After a page lands (or the window resets) at rest: bound the window on the next turn.
    func scheduleWindowBound() {
        guard !isWindowBoundScheduled else { return }
        isWindowBoundScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isWindowBoundScheduled = false
            self.boundWindowIfResting()
        }
    }

    /// Keeps the window near `windowTrimThreshold` for a reader at rest away from the newest
    /// message (the resting trim at the newest is `trimHistoryIfResting`).
    func boundWindowIfResting() {
        guard store.messages.count > ConversationStore.windowTrimThreshold, !isPinnedToBottom,
              !collectionView.isTracking, !collectionView.isDecelerating, !isScrollingToTop,
              activeFlights.isEmpty, pendingFlight == nil, replyTarget == nil, editingMessageID == nil,
              !isSelecting, replyOverlay == nil, let reader = readerMessageIndex() else { return }
        let keep = ConversationStore.windowKeepBelow
        let pinned = heldOpenRowIDs()
        let messages = store.messages
        let below = messages.count - 1 - reader
        if below > keep {
            // Far above the bottom of the window: the rows well below the reader wait on the device.
            store.trimNewer(below: messages[reader].id, keepingBelow: keep, preserving: pinned)
        } else if reader > keep {
            // Low in the window: the history well above the reader goes, and pages back in.
            let floor = reader - keep
            let kept = messages[floor...].reduce(0) { $0 + ($1.seq == nil ? 0 : 1) }
            store.trimOlder(keepingNewest: kept, preserving: pinned)
        }
    }

    /// Rows the interface holds open: selected, revealed, replied to, being edited.
    func heldOpenRowIDs() -> Set<String> {
        var pinned = selectedRowIDs
        if let revealRowID { pinned.insert(revealRowID) }
        if let editingMessageID { pinned.insert(editingMessageID) }
        if let reply = replyTarget { pinned.insert(reply.id) }
        return pinned
    }

    /// The message whose bubble is the first under the reader's top edge.
    func readerMessageIndex() -> Int? {
        let top = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
        for indexPath in collectionView.indexPathsForVisibleItems.sorted(by: { $0.item < $1.item }) {
            guard indexPath.item < rows.count, let frame = layout.frame(at: indexPath.item), frame.maxY > top,
                  case let .message(model) = rows[indexPath.item],
                  let message = store.message(rowID: model.rowID) else { continue }
            return store.messageIndex(id: message.id)
        }
        return nil
    }
}
#endif
