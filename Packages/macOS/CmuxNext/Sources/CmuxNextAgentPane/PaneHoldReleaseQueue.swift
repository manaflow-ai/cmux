public import AppKit

/// Optional check for outgoing views that may already be blank or closed (for example a
/// `BrowserChromeView` whose tab was released to a blank placeholder or whose Chromium browser closed).
/// Returning `false` prevents `PanePaintHold` from holding a blank view over an incoming view.
@MainActor
public protocol PanePaintHoldContentChecking: AnyObject {
    var hasPaintHoldContent: Bool { get }
}

/// A pane container whose controller can defer tab release while a pane close, paint hold,
/// pending cold replacement, or lone-pane close keeps the outgoing tab visible on screen.
@MainActor
public protocol PaneHoldReleaseHosting: AnyObject {
    func deferPaneHoldRelease(for key: String, _ body: @escaping @MainActor () -> Void) -> Bool
}

/// Manages deferred tab teardown closures while a pane keeps an outgoing tab visible across
/// a paint hold, a pending cold browser replacement, or a lone-pane close awaiting daemon removal.
@MainActor
public final class PaneHoldReleaseQueue {
    /// Tab release closures deferred while an outgoing tab stays displayed.
    private var pendingReleases: [String: [() -> Void]] = [:]
    /// Outgoing tab kept visible while a cold replacement browser is still initializing.
    public var heldOutgoingKeyForPendingBrowser: String?
    /// True after closing the pane's last tab when the layout cannot remove the pane locally
    /// (e.g. the screen's lone pane), keeping the closing tab visible until the daemon settles.
    public var awaitingDaemonPaneClose = false

    public init() {}

    public func deferRelease(for key: String, _ release: @escaping () -> Void) {
        pendingReleases[key, default: []].append(release)
    }

    public func clearPending(for key: String) {
        pendingReleases.removeValue(forKey: key)
    }

    public func takePending(for key: String) -> [() -> Void] {
        pendingReleases.removeValue(forKey: key) ?? []
    }

    public func drain(for key: String) {
        for work in takePending(for: key) { work() }
    }

    public func drainAll() {
        awaitingDaemonPaneClose = false
        heldOutgoingKeyForPendingBrowser = nil
        let pending = pendingReleases
        pendingReleases.removeAll()
        for works in pending.values {
            for work in works { work() }
        }
    }

    /// Defers `release` if `key` is currently held on screen by a closing pane, an active
    /// `PanePaintHold`, a pending cold browser swap, or a lone-pane close awaiting the daemon.
    public func holdsRelease(
        of key: String,
        paintHold: PanePaintHold,
        displayedContent: NSView?,
        currentTabKey: String?,
        selectedTabKey: String?,
        afterClosing: () -> Bool,
        isHeldByPaintHold: (NSView) -> Bool,
        _ release: @escaping @MainActor () -> Void
    ) -> Bool {
        if afterClosing() { return true }
        if let kept = paintHold.kept, isHeldByPaintHold(kept), paintHold.afterHold(of: kept, release) { return true }
        let holdsPending = heldOutgoingKeyForPendingBrowser == key && displayedContent != nil
        let holdsSwapping = currentTabKey == key && (selectedTabKey != key || awaitingDaemonPaneClose)
        if holdsPending || holdsSwapping {
            deferRelease(for: key, release)
            return true
        }
        return false
    }

    /// Drains deferred releases for `key`, re-deferring past `paintHold` if `key` is still kept on screen.
    public func drainPending(for key: String, paintHold: PanePaintHold, isHeldByPaintHold: (NSView) -> Bool) {
        let deferred = takePending(for: key)
        guard !deferred.isEmpty else { return }
        if let kept = paintHold.kept, isHeldByPaintHold(kept),
           paintHold.afterHold(of: kept, { for body in deferred { body() } }) { return }
        for body in deferred { body() }
    }

    /// Returns true if `displayedView` currently has live content that should stay on screen while
    /// a cold replacement browser initializes, recording `shownBefore` as the held outgoing key.
    public func keepOutgoingForPendingBrowser(displayedView: NSView?, shownBefore: String?) -> Bool {
        guard let current = displayedView, !current.isHidden else { return false }
        if let check = current as? any PanePaintHoldContentChecking, !check.hasPaintHoldContent {
            return false
        }
        if heldOutgoingKeyForPendingBrowser == nil {
            heldOutgoingKeyForPendingBrowser = shownBefore
        }
        return true
    }

    /// Shows either the live outgoing view (kept while a cold browser initializes), an awaiting chrome,
    /// or regular content. Returns `true` when the live outgoing view was kept displayed.
    public func showPendingBrowserOrContent(
        isPendingBrowser: Bool,
        displayedView: NSView?,
        shownBefore: String?,
        showAwaitingChrome: () -> Void,
        showRegular: () -> Void
    ) -> Bool {
        guard isPendingBrowser else {
            showRegular()
            return false
        }
        if keepOutgoingForPendingBrowser(displayedView: displayedView, shownBefore: shownBefore) {
            return true
        }
        showAwaitingChrome()
        return false
    }

    /// Post-commit cleanup after `showSelected()` finishes showing the selected tab.
    public func finishShowSelected(
        keptOutgoing: Bool,
        key: String?,
        shownBefore: String?,
        keepBrowserVisible: () -> Void,
        drainPending: (String) -> Void
    ) {
        if !keptOutgoing, let heldKey = heldOutgoingKeyForPendingBrowser {
            heldOutgoingKeyForPendingBrowser = nil
            if heldKey != key { drainPending(heldKey) }
        }
        keepBrowserVisible()
        if let shownBefore, shownBefore != key, shownBefore != heldOutgoingKeyForPendingBrowser {
            drainPending(shownBefore)
        }
    }

    /// Settles tab closes for a pane, clearing pending holds on failure/unknown and waiting for
    /// daemon confirmation on lone-pane closes before releasing.
    public func settleClose(
        keys: [String],
        failed: Bool,
        unknown: Bool,
        tabExists: (String) -> Bool,
        finishPaneClose: () -> Void,
        whenApplied: ((@escaping @MainActor () -> Void) -> Void)?,
        showSelected: @escaping @MainActor () -> Void,
        release: @escaping @MainActor (String) -> Void
    ) {
        let wasAwaiting = awaitingDaemonPaneClose
        if failed || unknown {
            awaitingDaemonPaneClose = false
            for key in keys where failed || tabExists(key) { clearPending(for: key) }
        }
        finishPaneClose()
        guard !failed else { return }
        let releasable = unknown ? keys.filter { !tabExists($0) } : keys
        guard awaitingDaemonPaneClose, let whenApplied else {
            awaitingDaemonPaneClose = false
            if wasAwaiting, !releasable.isEmpty { showSelected() }
            for key in releasable { release(key) }
            return
        }
        whenApplied { [weak self] in
            guard let self, self.awaitingDaemonPaneClose else { return }
            self.awaitingDaemonPaneClose = false
            showSelected()
            for key in releasable { release(key) }
        }
    }
}

extension PanePaintHold {
    /// Runs `body` when `view` (or a descendant of `kept`, such as a tab inside a held workspace)
    /// stops showing; false when this hold keeps no such view and the caller goes on now.
    public func afterHold(of view: NSView, _ body: @escaping () -> Void) -> Bool {
        guard let kept, kept === view || view.isDescendant(of: kept) else { return false }
        afterEnd.append(body)
        return true
    }

    /// Safety invariant: if the outgoing view leaves its host while a hold is active
    /// (for example due to an external teardown or reparenting), end the hold immediately
    /// without re-entrantly retiring `subview` inside AppKit's `willRemoveSubview(_:)`,
    /// so `incoming` never stays at `alphaValue == 0` with nothing drawn beneath it.
    public func outgoingDidLeave(_ subview: NSView) {
        guard !isEnding, holding, outgoing === subview else { return }
        end(token, releasesOutgoing: false)
    }

    /// Cancels an active hold on teardown without invoking release/ended callbacks, freeing timers and view refs.
    /// Pass `drainDeferred: true` on host teardown so closures registered via `afterHold` run
    /// and never leak closed tabs or workspaces.
    public func cancel(drainDeferred: Bool = false) {
        token &+= 1; holding = false; deadline.cancel()
        release = nil; ended = nil
        let deferred = drainDeferred ? afterEnd : []
        afterEnd = []
        releasePlace(); cancelUnseen()
        #if DEBUG || CMUX_BENCH_HOOKS
        journalEnd("cancel", incoming: incoming)
        #endif
        incoming?.alphaValue = 1; outgoing = nil; incoming = nil
        for body in deferred { body() }
    }
}

extension NSView {
    /// Neither it nor an ancestor is fully transparent.
    public var isOpaqueUpToItsWindow: Bool {
        sequence(first: self, next: \.superview).allSatisfy { $0.alphaValue > 0 }
    }

    /// Defers `body` while a container's hold keeps this view on screen: it runs when the hold ends, in that frame.
    public func deferredPastPaintHold(_ body: @escaping () -> Void) -> Bool {
        let holds = sequence(first: self, next: { $0.superview }).dropFirst().lazy.compactMap { ($0 as? PaintHoldHosting)?.paintHold }
        return holds.contains { $0.afterHold(of: self, body) }
    }

    /// Defers `body` when an enclosing `PaintHoldHosting` holds this view on screen OR when
    /// an enclosing `PaneHoldReleaseHosting` holds `key`'s release (closing pane, pending
    /// cold replacement, or lone-pane close awaiting daemon removal).
    public func deferredPastPaneHold(for key: String, _ body: @escaping @MainActor () -> Void) -> Bool {
        if deferredPastPaintHold(body) { return true }
        for ancestor in sequence(first: self, next: { $0.superview }).dropFirst() {
            if let paneHost = ancestor as? any PaneHoldReleaseHosting,
               paneHost.deferPaneHoldRelease(for: key, body) {
                return true
            }
        }
        return false
    }
}
