import CmuxNextSettings

/// A hidden page gets no whole-state pushes (plans/cmux-next/PATTERNS.md P10, Chrome's rule: a page nobody sees costs
/// nothing). While ``PageRouter/holdsPushes`` is on, an event of a subscription whose events are each the whole
/// newest state replaces that subscription's held event instead of going to the page; when it turns off (the page
/// shows), each held event goes once, in subscription order, before the page's view tells the engine it shows.
///
/// Whole state: the built-in connection stream (`{connected}`), and a provider's stream it names
/// (``PageProvider/keepsNewestOnly(stream:)``). Every other event goes at once, hidden page or not: a command, a
/// popup or swipe event, a reply, a host call, and a stream whose events each matter (a row, a delta), which a
/// page never shown would otherwise pile up without bound.
extension PageRouter {
    /// Whether subscription `sub`'s events are each its whole newest state.
    func keepsNewestOnly(_ sub: UInt64) -> Bool {
        if let name = builtIn[sub] { return name == PageNativeOp.pageConnection }
        guard let stream = streamProviders[sub] else { return false }
        return stream.provider.keepsNewestOnly(stream: stream.name)
    }

    /// Whether an event of `sub` waits for the page to show. The page may have come into sight with no callback of its
    /// own (an ancestor moved from a hidden container into a shown one in the same window), so its view reads its sight
    /// again first (``sightCheck``): a page found shown sends what it held, and this event goes at once. One walk up
    /// the page's ancestors per event that would wait.
    func holds(_ sub: UInt64) -> Bool {
        guard holdsPushes, keepsNewestOnly(sub) else { return false }
        held.removeValue(forKey: sub) // this event replaces it, held or sent
        sightCheck?()
        return holdsPushes
    }

    /// Sends each held event once (the page shows).
    func releaseHeld() {
        let events = held
        held.removeAll()
        for sub in events.keys.sorted() {
            guard let event = events[sub] else { continue }
            deliver(sub: sub, event.data, publicationID: event.publicationID)
        }
    }

    /// The subscriptions that hold an event for the page to show (tests).
    var heldSubscriptions: [UInt64] { held.keys.sorted() }
}
