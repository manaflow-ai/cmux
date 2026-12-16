#if canImport(UIKit) && DEBUG
import CmuxConversationCore
import UIKit

/// `CMUX_MOBILE_CHIEF_TOP_TAP_STORM=TAPS,GAP_MS` (`ChiefTopTapStormUITests`): each real tap on the status bar is followed
/// by `TAPS` more through UIKit's own handler (`-[UIScrollView _scrollToTopIfPossible:]`), `GAP_MS` apart (0: all on the
/// next turn of the main queue). XCUITest waits for the app to go idle before each of its taps (about 0.4 s apart), too
/// slow for a thumb tapping the status bar again and again.
///
/// The transcript's accessibility value, which the test reads, is `storms S stale K messages M oldest O`. `stale`
/// counts pages asked for while the store already held older messages than the rows showed: a landed page still being
/// measured or held, which leaves the rows' top stale (the reader reads as at the top, and the page above that one was
/// asked for too).
extension ConversationViewController {
    static let topTapStorm: (taps: Int, gap: Double)? = {
        guard let spec = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHIEF_TOP_TAP_STORM"] else { return nil }
        let parts = spec.split(separator: ",").compactMap { Double($0) }
        guard parts.count == 2, parts[0] >= 1 else { return nil }
        return (Int(parts[0]), max(0, parts[1]) / 1000)
    }()

    private static var storming = false
    private static var storms = 0
    private static var staleAsks = 0

    func stormAfterTap() {
        guard let storm = Self.topTapStorm, !Self.storming else { return }
        Self.storming = true
        Self.storms += 1
        var left = storm.taps
        func next() {
            DispatchQueue.main.asyncAfter(deadline: .now() + storm.gap) { [weak self] in
                guard let self, left > 0 else {
                    Self.storming = false
                    self?.publishStormState()
                    return
                }
                left -= 1
                self.stormTap()
                next()
            }
        }
        next()
    }

    private func stormTap() {
        let selector = NSSelectorFromString("_scrollToTopIfPossible:")
        if collectionView.responds(to: selector), let method = class_getInstanceMethod(UIScrollView.self, selector) {
            typealias Tap = @convention(c) (AnyObject, Selector, Bool) -> Bool
            _ = unsafeBitCast(method_getImplementation(method), to: Tap.self)(collectionView, selector, true)
            return
        }
        guard collectionView.scrollsToTop, scrollViewShouldScrollToTop(collectionView) else { return }
        collectionView.setContentOffset(CGPoint(x: 0, y: -collectionView.adjustedContentInset.top), animated: true)
    }

    /// A page above is asked for: stale when the store already holds messages older than the rows' oldest.
    func noteOlderAsk() {
        guard Self.topTapStorm != nil else { return }
        let rowsOldest = rows.lazy.compactMap { row -> Int? in
            if case let .message(model) = row { return model.message.seq }
            return nil
        }.first
        let storeOldest = store.messages.first(where: { $0.seq != nil })?.seq
        if let rowsOldest, let storeOldest, storeOldest < rowsOldest { Self.staleAsks += 1 }
        publishStormState()
    }

    /// The transcript's accessibility value carries the count (the transcript's value is otherwise unused).
    func publishStormState() {
        guard Self.topTapStorm != nil else { return }
        let oldest = store.messages.first(where: { $0.seq != nil })?.seq ?? -1
        collectionView.accessibilityValue =
            "storms \(Self.storms) stale \(Self.staleAsks) messages \(store.messages.count) oldest \(oldest)"
    }
}
#endif
