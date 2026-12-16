import AppKit

/// A spare claimed ahead of its page's first open (``KeptPage``).
///
/// A page claimed at its key waits, under its pane's hold, for the claim's round trip and then for its first reads.
/// Claimed when the spare is ready, it has read by the time the key comes. For everything else the pool is as it
/// was: the host counts as claimed, no other spare is made until the page is first shown (so there is no web
/// process more than with the spare parked), and whatever drops the spare drops a host nobody was shown with it
/// (``dropSpare()``): memory pressure, the last main window closed, a projection, an engine that no longer serves
/// the page from WebKit. Another pooled page that opens first takes the host as the spare it was (``yieldAhead()``).
extension PageHostPool {
    /// Runs `claim`, which claims the ready spare as an open would
    /// (``claim(_:routes:route:documentAttributes:options:surface:dynamicResources:window:focus:)``), and returns that
    /// host. Nil, with nothing kept, when no spare is ready, when one already waits ahead, or when `claim` made
    /// another view than the spare (closed here: no page loads cold ahead of its open).
    ///
    /// - Parameter dropped: runs when the pool drops the host before it was shown; its owner forgets it there.
    public func claimingAhead(_ claim: () -> PageWebView?, dropped: @escaping @MainActor () -> Void) -> PageWebView? {
        guard ahead == nil, let host = spare, spareReady, host.isPooled, !projectionIsOpen() else { return nil }
        let made = claim()
        guard made === host else {
            made?.close()
            return nil
        }
        ahead = (host, dropped)
        timer.cancel() // the claim asked for the next spare: none is made while this host waits
        return host
    }

    /// `host` is about to be shown. One claimed ahead is a claimed host like any other from here on, and the pool
    /// makes its next spare as after any claim. False when a projection opened since the claim
    /// (``projectionIsOpen``): the host holds the shipped document, so it was dropped (its `dropped` ran) and the
    /// caller opens the page as if none had been made.
    public func showAhead(_ host: PageWebView) -> Bool {
        guard ahead?.host === host else { return true }
        guard !projectionIsOpen() else {
            dropSpare()
            return false
        }
        ahead = nil
        scheduleBuild()
        return true
    }

    /// The page made ahead is wanted, its owner is at rest by its own rule (quiet input alone, ``KeptPage``) and no
    /// spare is ready: the spare is built now. This pool's own deadline also waits for terminal output and frames
    /// to stop, so a session whose terminals never pause got no spare, and its Settings page was made at the key.
    /// Whatever else holds a build holds this one (``shouldBuild``, memory pressure, an open menu), and the spare's
    /// readiness tells the owner (``onSpareReady``). It costs one page made while terminals print.
    public func buildAhead() {
        guard shouldBuild, !isTrackingMenu() else { return }
        watchMemoryPressure()
        guard memoryPressure.allowsWarming() else { return }
        timer.cancel()
        startBuild()
    }

    /// Whether a host claimed ahead waits for its first show.
    public var holdsAhead: Bool { ahead != nil }

    /// Another page's claim came while a host waits ahead: it is the ready spare again, for that claim, and its owner
    /// forgets it. That page loads its own document in it, as in any spare; the page it was made for claims at its key.
    func yieldAhead() {
        guard let ahead, spare == nil else { return }
        self.ahead = nil
        claimed.removeValue(forKey: ObjectIdentifier(ahead.host))
        ahead.dropped()
        spare = ahead.host
        spareReady = true
    }

    /// Closes the host claimed ahead and not shown yet, and tells its owner.
    func dropAhead() {
        guard let ahead else { return }
        self.ahead = nil
        claimed.removeValue(forKey: ObjectIdentifier(ahead.host))
        ahead.host.close()
        ahead.dropped()
    }
}
