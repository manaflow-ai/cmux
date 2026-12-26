import AppKit

/// Wheel scrolling inside a card (u3320). The card window ignores the mouse (hit tests look
/// through it), so it never gets a wheel event itself: the coordinator hands it the ones whose
/// pointer is on the card.
extension HoverCardPanel {
    /// Scrolls the card's innermost visible scroll view under `screenPoint` that can move in
    /// `event`'s direction, chaining to an enclosing scrollable view (e.g. from an inner timeline to
    /// the outer details scroll view when the timeline fits or hits its edge), else the innermost
    /// scroll view under the pointer or the first one. False when the card has no scroll view.
    @discardableResult
    func scrollCard(with event: NSEvent, at screenPoint: CGPoint) -> Bool {
        let scrollViews = Self.scrollViews(in: glass.contentView)
        guard !scrollViews.isEmpty else { return false }
        let under = scrollViews.filter { view in
            guard let window = view.window else { return false }
            return window.convertToScreen(view.convert(view.bounds, to: nil)).contains(screenPoint)
        }
        for view in under.reversed() where Self.scroll(view, by: event) {
            return true
        }
        guard let fallback = under.last ?? scrollViews.first else { return false }
        _ = Self.scroll(fallback, by: event)
        return true
    }

    /// Moves `scrollView` by the wheel's delta, clamped to its document. Returns true when the
    /// scroll origin actually moved. The card window is not an event target, so
    /// `NSScrollView.scrollWheel(with:)` (which may hand the gesture to responsive scrolling) is not
    /// used: the clip view moves at once.
    @discardableResult
    static func scroll(_ scrollView: NSScrollView, by event: NSEvent) -> Bool {
        guard let document = scrollView.documentView else { return false }
        let clip = scrollView.contentView
        let lineHeight: CGFloat = event.hasPreciseScrollingDeltas ? 1 : max(scrollView.verticalLineScroll, 10)
        let dy = event.scrollingDeltaY * lineHeight
        let maxY = max(0, document.frame.height - clip.bounds.height)
        guard maxY > 0.5 else { return false }
        var origin = clip.bounds.origin
        let nextY = min(max(origin.y + (clip.isFlipped ? -dy : dy), 0), maxY)
        guard abs(nextY - origin.y) > 0.01 else { return false }
        origin.y = nextY
        clip.scroll(to: origin)
        scrollView.reflectScrolledClipView(clip)
        return true
    }

    /// The visible scroll views under `root`, a parent before its children.
    static func scrollViews(in root: NSView) -> [NSScrollView] {
        var out: [NSScrollView] = []
        var pending: [NSView] = [root]
        while !pending.isEmpty {
            let view = pending.removeFirst()
            guard !view.isHidden else { continue }
            if let scroll = view as? NSScrollView { out.append(scroll) }
            pending.append(contentsOf: view.subviews)
        }
        return out
    }
}
