#if canImport(UIKit) && DEBUG
import CmuxConversationCore
import UIKit

/// One message bubble as the transcript draws it in a frame (presentation layers), in the
/// conversation view's coordinates.
public struct ConversationBenchRow: Sendable {
    public var id: String
    public var top: CGFloat
    public var bottom: CGFloat
}

/// What the transcript shows in one display frame, for a bench that judges motion from outside
/// (`cmux-next-ios/verify/chief-bench.md`). Read-only: taking one changes nothing.
public struct ConversationBenchFrame: Sendable {
    /// Message bubbles on screen, top to bottom.
    public var rows: [ConversationBenchRow] = []
    /// The scroll offset as drawn, and the content's height.
    public var offsetY: CGFloat = 0
    public var contentHeight: CGFloat = 0
    /// How far the drawn offset is from the bottom rest (0: the newest row sits on the composer).
    public var gapToBottom: CGFloat = 0
    /// How far the drawn offset is from the top rest (0: the oldest loaded row is at the top).
    public var topGap: CGFloat = 0
    /// The transcript's height on screen.
    public var viewportHeight: CGFloat = 0
    /// The composer's top edge as drawn.
    public var composerTop: CGFloat = 0
    public var isTracking = false
    public var isDecelerating = false
    public var isPinnedToBottom = false
    /// The top-of-history spinner row is on screen: the reader reached the loaded window's edge.
    public var showsLoadingRow = false
    /// The window the store holds, and what the transcript built from it.
    public var messageCount = 0
    public var rowCount = 0
    public var oldestSeq: Int?
    public var newestSeq: Int?
    public var olderLoading = false
    /// The oldest and newest messages among the rows the transcript has applied (a landed page
    /// is in the store before its measured rows are on screen).
    public var rowsOldestSeq: Int?
    public var rowsNewestSeq: Int?
    /// How much of the conversation's view is inside the window as drawn (0 to 1): a screen
    /// being pushed starts outside it.
    public var visibleFraction: CGFloat = 1
    /// Rows have been laid out and positioned at least once.
    public var hasPositioned = false
}

/// One transcript update, as it left the rows that were on screen before and after it.
public struct ConversationBenchUpdate: Sendable {
    /// `reset`, `prepended`, `live`, `typing`, ...
    public var change: String
    /// The reader followed the bottom (the newest row sits on the composer), so rows above a
    /// new message are meant to move up, animated.
    public var followsBottom: Bool
    /// The largest distance a bubble on screen before and after the update moved (its resting
    /// place, model layers).
    public var moved: CGFloat
    /// That movement runs as an animation (false: it happened in one frame).
    public var animated: Bool
    /// An arrival taller than the screen under a following reader: it lands with the newest
    /// message at rest and no motion (`ConversationArrivalMotion`), by design.
    public var landsInPlace: Bool
    /// The time the update took on the main thread (ms).
    public var milliseconds: Double
    /// The bubble that moved the farthest, and its top edge before and after.
    public var movedRowID: String?
    public var movedFrom: CGFloat = 0
    public var movedTo: CGFloat = 0
}

extension ConversationViewController {
    /// Each message bubble on screen, by row id: its top edge in the view (resting place).
    func benchBubbleTops() -> [String: CGFloat] {
        var tops: [String: CGFloat] = [:]
        let offset = collectionView.contentOffset.y
        let width = collectionView.bounds.width
        for indexPath in collectionView.indexPathsForVisibleItems where indexPath.item < rows.count {
            guard case let .message(model) = rows[indexPath.item], let frame = layout.frame(at: indexPath.item) else { continue }
            let content = layoutCache.layout(for: model, width: width, margins: transcriptMargins).contentFrame
            tops[model.rowID] = frame.minY + content.minY - offset
        }
        return tops
    }

    /// Reports an update to the bench: called at the end of `apply`, with the bubbles' places
    /// from before it.
    func benchReport(_ change: ConversationStoreChange, before: [String: CGFloat], followsBottom: Bool, landsInPlace: Bool, start: CFTimeInterval) {
        guard let observer = benchUpdateObserver else { return }
        let after = benchBubbleTops()
        var moved: CGFloat = 0
        var movedRow: (String, CGFloat, CGFloat)?
        for (id, top) in after {
            guard let old = before[id] else { continue }
            if abs(top - old) > moved { movedRow = (id, old, top) }
            moved = max(moved, abs(top - old))
        }
        let animated = collectionView.layer.animationKeys()?.isEmpty == false
            || collectionView.visibleCells.contains { $0.layer.animationKeys()?.isEmpty == false }
        let name: String
        switch change {
        case .reset: name = "reset"
        case .prepended: name = "prepended"
        case .appended: name = "appended"
        case .live: name = "live"
        case .typing: name = "typing"
        case .older: name = "older"
        default: name = "other"
        }
        observer(ConversationBenchUpdate(change: name, followsBottom: followsBottom, moved: moved, animated: animated, landsInPlace: landsInPlace,
                                         milliseconds: (CACurrentMediaTime() - start) * 1000,
                                         movedRowID: movedRow?.0, movedFrom: movedRow?.1 ?? 0, movedTo: movedRow?.2 ?? 0))
    }

    /// The transcript as drawn now.
    public func benchFrame() -> ConversationBenchFrame {
        var frame = ConversationBenchFrame()
        guard isViewLoaded else { return frame }
        // What the next frame shows. An animated layer is drawn where its presentation layer
        // is; any other is drawn where the model puts it. (A presentation layer still holds the
        // last frame's values inside the turn that changed them: read after a page landed, it
        // gave the old scroll offset with the new rows, a 10,000 pt "jump" nobody saw.)
        func drawnFrame(_ layer: CALayer) -> CGRect {
            layer.animationKeys()?.isEmpty == false ? layer.presentation()?.frame ?? layer.frame : layer.frame
        }
        let scroll = collectionView.layer
        let drawn = scroll.animationKeys()?.isEmpty == false ? scroll.presentation()?.bounds ?? scroll.bounds : scroll.bounds
        let width = collectionView.bounds.width
        frame.offsetY = drawn.minY
        frame.contentHeight = collectionView.contentSize.height
        frame.gapToBottom = bottomOffset.y - drawn.minY
        frame.topGap = drawn.minY + collectionView.adjustedContentInset.top
        frame.viewportHeight = collectionView.bounds.height
        frame.composerTop = drawnFrame(composerContainer.layer).minY
        frame.isTracking = collectionView.isTracking
        frame.isDecelerating = collectionView.isDecelerating
        frame.isPinnedToBottom = isPinnedToBottom
        frame.hasPositioned = hasPositionedInitially
        frame.messageCount = store.messages.count
        frame.rowCount = rows.count
        frame.oldestSeq = store.messages.first { $0.seq != nil }?.seq
        frame.newestSeq = store.messages.last { $0.seq != nil }?.seq
        frame.olderLoading = store.older == .loading
        for row in rows {
            guard case let .message(model) = row, let seq = model.message.seq else { continue }
            frame.rowsOldestSeq = seq
            break
        }
        for row in rows.reversed() {
            guard case let .message(model) = row, let seq = model.message.seq else { continue }
            frame.rowsNewestSeq = seq
            break
        }
        if let window = view.window {
            // Presentation layers all the way up: a push moves an ancestor, not this view.
            let own = view.layer.presentation() ?? view.layer
            let screen = window.layer.presentation() ?? window.layer
            let place = own.convert(own.bounds, to: screen)
            let area = place.width * place.height
            let inside = place.intersection(screen.bounds)
            frame.visibleFraction = area > 0 && !inside.isNull ? inside.width * inside.height / area : 0
        } else {
            frame.visibleFraction = 0
        }
        for cell in collectionView.visibleCells {
            if cell is LoadingCell {
                let place = drawnFrame(cell.layer)
                if place.maxY - drawn.minY > 0 { frame.showsLoadingRow = true }
                continue
            }
            guard let cell = cell as? MessageCell, let model = cell.model else { continue }
            let place = drawnFrame(cell.layer)
            let content = layoutCache.layout(for: model, width: width, margins: transcriptMargins).contentFrame
            // Where the bubble is drawn: its row's frame, the scroll, and any offset on top of
            // the layout (a glide's transform, a dynamics lag).
            let lift = cell.layer.sublayerTransform.m42 + cell.contentView.transform.ty
            let top = place.minY - drawn.minY + content.minY + lift
            frame.rows.append(ConversationBenchRow(id: model.rowID, top: top, bottom: top + content.height))
        }
        frame.rows.sort { $0.top < $1.top }
        return frame
    }

    /// Called with every transcript update while set (nil costs nothing).
    public var benchOnUpdate: ((ConversationBenchUpdate) -> Void)? {
        get { benchUpdateObserver }
        set { benchUpdateObserver = newValue }
    }

    /// What the transcript holds in memory beside the store's window: measured row layouts.
    public var benchLayoutCount: Int { layoutCache.entryCount }

    /// Jumps to the conversation's newest message, as a send does.
    public func benchJumpToNewest() { jumpToNewest() }

    /// Whether the store's window holds the newest message.
    public var benchIsAtNewest: Bool { store.isAtNewest }

    /// A tap on the status bar, through UIKit's own handler for one (`-[UIScrollView _scrollToTopIfPossible:]`, which asks
    /// the delegate and starts the scroll to the top), so a bench can tap faster than XCUITest, which waits for the app
    /// to go idle before each tap (about 0.4 s apart). Whether UIKit started a scroll.
    @discardableResult
    public func benchStatusBarTap() -> Bool {
        let selector = NSSelectorFromString("_scrollToTopIfPossible:")
        if collectionView.responds(to: selector), let method = class_getInstanceMethod(UIScrollView.self, selector) {
            typealias Tap = @convention(c) (AnyObject, Selector, Bool) -> Bool
            return unsafeBitCast(method_getImplementation(method), to: Tap.self)(collectionView, selector, true)
        }
        guard collectionView.scrollsToTop, scrollViewShouldScrollToTop(collectionView) else { return false }
        collectionView.setContentOffset(CGPoint(x: 0, y: -collectionView.adjustedContentInset.top), animated: true)
        return true
    }

    /// Scrolls by `screens` viewports (negative: toward older messages), as a scripted reader:
    /// the bottom pin follows where the scroll ends, as it does after a finger's.
    public func benchScroll(byScreens screens: CGFloat, animated: Bool) {
        let inset = collectionView.adjustedContentInset
        let lowest = -inset.top
        let target = min(bottomOffset.y, max(lowest, collectionView.contentOffset.y + screens * collectionView.bounds.height))
        isPinnedToBottom = store.isAtNewest && target >= bottomOffset.y - 44
        collectionView.setContentOffset(CGPoint(x: 0, y: target), animated: animated)
        if !animated, isPinnedToBottom { trimHistoryIfResting() }
    }
}
#endif
