public import AppKit
import CmuxNextWakeups

/// The page kept warm for a page tab's next open (Settings): made, loaded and drawn ahead of the key, so that the
/// key makes nothing, reads nothing and waits for no frame.
///
/// Cmd-, claimed the pool's parked spare at the key: the claim's round trip, the page's first reads, then a frame
/// at the pane's size, with the pane holding what it showed. 16 refreshes from the tab to the page in a session of
/// 1,500 workspaces (film 2026-12-08). All of that is now done at rest (``warm()``), so never in the launch's turn
/// nor in a key's. Rest is quiet input alone, the New Tab pool's rule: no key, click, drag or scroll for the pool's
/// idle interval, and no menu open. Terminal output and frames do not hold it: the pool's own rule counts them, and
/// a session whose terminals print without a pause never rested by it, so its Settings page was always made at the
/// key. It costs one page made while terminals print.
///
/// - The pool's ready spare is claimed ahead (``PageHostPool/claimingAhead(_:dropped:)``); with none ready the pool
///   builds one now (``PageHostPool/buildAhead()``) and it is claimed when it is ready, if input stayed quiet, else
///   at the next rest (``spareReady()``). The page reads its values then, and the subscriptions every open page has
///   bring it each later change.
/// - The page the next open takes waits in the target window, out of sight (``PageOffscreenParking``, where the New
///   Tab spare waits), at the size of the pane content that open fills, and draws there. The open moves it into its
///   pane in the key's turn: WebKit sees it stay in a window, and the frame it holds was laid out for that size. At
///   another size (the pane changed since the last rest) the pane keeps what it showed until the page drew there
///   (``PageDrawnSize/redrawIfStale()``), as for any page.
///
/// Pages wait per app, not per window: one made ahead at most, and one a tab showed, kept when its tab closes (a
/// page kept before is closed then). The kept one is the next open's page, on the section it was left on; with
/// none kept, the one made ahead is. A closed tab's page goes where it waits in the turn its tab's view leaves
/// the window (``closed(_:)``), so it never is out of one and its paint stands for a key right after the close.
///
/// It costs no web process more than the parked spare did: the page made ahead is that spare, the pool builds no
/// other one until it is first shown, and whatever drops the spare (memory pressure, the last window closed, a
/// projection, an engine that no longer serves the page from WebKit) drops a page nobody was shown. Another pooled
/// page that opens first takes the host as the spare it was. The open then makes its page at the key, as before.
/// While it waits in the window WebKit counts the page visible, which is what keeps its frame drawn.
@MainActor
public final class KeptPage {
    /// What the opens found and what was done ahead of them, since launch (read by tests).
    public struct Counts: Sendable, Equatable {
        /// Pages made from the pool's ready spare, at rest.
        public var madeAhead = 0
        /// Opens handed a page that was already made (made ahead, or kept from a closed tab).
        public var taken = 0
        /// Opens that made their page at the key: no page waited.
        public var madeAtKey = 0
        /// Times the waiting page was put where it draws, or given another size there, at rest.
        public var parks = 0

        public init() {}
    }

    private weak var pool: PageHostPool?
    private let quiet: @MainActor (Duration) -> Bool
    private let size: @MainActor () -> CGSize?
    private let make: @MainActor (String?) -> PageWebView?
    /// A page a tab showed, kept since that tab closed: the next open's page.
    private var kept: PageWebView?
    /// The pool's spare made into the page ahead of an open, shown to nobody yet.
    private var ahead: PageWebView?
    /// The pages tabs show, by tab.
    private var shown: [String: PageWebView] = [:]
    /// Where the next open's page waits and draws, in the pool's target window.
    let parking = PageOffscreenParking()
    private let timer: DemandTimer
    public private(set) var counts = Counts()

    /// - Parameters:
    ///   - quiet: whether the person's input has rested for a time (the app's `inputQuiet(for:)`).
    ///   - size: the size of the pane content the next open fills (the target window's focused pane); nil when
    ///     there is none, and the page then waits out of any window and draws at its open.
    ///   - make: makes the page as an open does: a claim of the pool's spare, else a page made cold.
    public init(pool: PageHostPool?, clock: any Clock<Duration> = ContinuousClock(),
                quiet: @escaping @MainActor (Duration) -> Bool,
                size: @escaping @MainActor () -> CGSize?, make: @escaping @MainActor (String?) -> PageWebView?) {
        self.pool = pool
        self.quiet = quiet
        self.size = size
        self.make = make
        timer = DemandTimer(owner: "KeptPage.warm", clock: clock)
    }

    /// The page the next open is handed, if one waits.
    public var page: PageWebView? { kept ?? ahead }

    /// A want of the next open's page: the launch's, the pool's spare is ready, a page was taken, dropped or its tab
    /// closed, the pane the open fills changed. Nothing is done here (it is called from a key's turn and from each
    /// frame of a divider drag): the work runs once the person's input has rested for the pool's idle interval with
    /// no menu open.
    public func warm() {
        guard let pool, !timer.isScheduled else { return }
        timer.schedule(after: pool.policy.idleInput) { @MainActor [weak self] in self?.rested() }
    }

    private func rested() {
        guard let pool else { return }
        guard !pool.isTrackingMenu(), quiet(pool.policy.idleInput) else { return warm() }
        settle()
    }

    /// The pool's spare is ready (``PageHostPool/onSpareReady``: a turn of the build's own, never a key's nor the
    /// launch's). When the person's input has rested for the idle interval by then, as it has when nothing was
    /// pressed through a build that a rest asked for, this is the rest: the page is made here, not one interval
    /// later, so the time after a launch in which Cmd-, still makes its page is that much shorter. Otherwise it is
    /// a want like any other (``warm()``).
    public func spareReady() {
        guard let pool, !pool.isTrackingMenu(), quiet(pool.policy.idleInput) else { return warm() }
        timer.cancel()
        settle()
    }

    /// At rest: makes the next open's page when none waits (from the pool's ready spare, which is built now when
    /// there is none), and puts the one that waits where it draws at the size that open gives it.
    func settle() {
        guard let pool else { return }
        if kept?.isClosed == true { kept = nil }
        if kept == nil, ahead == nil {
            ahead = pool.claimingAhead({ make(nil) }) { [weak self] in self?.aheadDropped() }
            if ahead != nil { counts.madeAhead += 1 } else { pool.buildAhead() } // its readiness asks again (``warm()``)
        }
        guard let page, page.superview == nil || page.superview === parking, let content = pool.target?.contentView,
              let pane = size(), pane.width >= 1, pane.height >= 1 else { return }
        let frame = PageOffscreenParking.frame(in: content.bounds, size: pane)
        // Drawn there, at this size: nothing to do.
        if page.superview === parking, parking.superview === content, parking.frame == frame, page.frame == parking.bounds { return }
        // Out of any window since its tab closed: this is its return to one, where nobody sees it.
        if page.window == nil { page.drawn.returns() }
        if parking.superview !== content { content.addSubview(parking, positioned: .below, relativeTo: nil) }
        if page.superview !== parking {
            lay(page, at: pane) // sized before it is in: the web content lays out once
            parking.addSubview(page)
        }
        parking.fit(to: pane)
        page.drawn.cameOnScreen(in: parking)
        counts.parks += 1
    }

    /// The view the tab `key` shows, on `route` when one is given: the page that waits, else one made here. Either
    /// way the next one is wanted (``warm()``).
    public func view(for key: String, route: String?) -> PageWebView? {
        defer { warm() }
        guard let page = take(for: key) else {
            counts.madeAtKey += 1
            guard let made = make(route) else { return nil }
            shown.updateValue(made, forKey: key)?.close()
            return made
        }
        counts.taken += 1
        if page.window == nil {
            page.drawn.returns(at: route) // out of any window: a return, the first of which owes its frame
        } else {
            if let route { page.reopen(route: route) }
            // Its pane takes it in this turn and WebKit sees it stay in a window. A tab opened without being shown
            // (automation) leaves it out of one: its show is then a return too.
            AfterFrameCommit().run { [weak page] in
                if let page, page.window == nil { page.drawn.returns() }
            }
        }
        if let old = shown.updateValue(page, forKey: key), old !== page { old.close() }
        return page
    }

    /// Drops the page kept from a closed tab (e.g. under memory pressure), closing its web view.
    public func dropKept() {
        guard let page = kept else { return }
        kept = nil
        page.removeFromSuperview()
        page.close()
    }

    /// Releases hidden tab `key`'s page for hibernation without retaining it in `kept` or warming another.
    public func hibernate(_ key: String) {
        guard let page = shown.removeValue(forKey: key) else { return }
        page.removeFromSuperview()
        page.close()
    }

    /// The tab `key` closed: its page is the one kept for the next open (one per app: a page kept before is closed),
    /// and it goes where it waits in this turn (``stay(_:)``).
    public func closed(_ key: String) {
        guard let page = shown.removeValue(forKey: key) else { return }
        if let old = kept, old !== page {
            old.removeFromSuperview()
            old.close()
        }
        kept = page
        stay(page)
        warm()
    }

    /// Puts the page a closed tab showed where it waits, in the turn its tab's view left the window, at the size it
    /// has. WebKit sees a view that leaves a window and enters one within a turn stay in it, so the page keeps the
    /// frame it holds: its paint stands, and a key that comes before the next rest waits for no frame. Put there
    /// only at rest, it was out of any window until then, and its return owed a frame: Cmd-W on Settings, then
    /// Cmd-, showed the tab six refreshes before its page (film 2026-12-08). The rest gives it another size only
    /// when its pane's changed (``settle()``). With no window to wait in it stays out of one, and its open is a
    /// return, as before.
    private func stay(_ page: PageWebView) {
        let size = page.frame.size
        guard page.superview == nil, !page.isClosed, size.width >= 1, size.height >= 1,
              let content = pool?.target?.contentView else { return }
        if parking.superview !== content {
            content.addSubview(parking, positioned: .below, relativeTo: nil)
            parking.frame = PageOffscreenParking.frame(in: content.bounds, size: size)
        }
        lay(page, at: size)
        parking.addSubview(page)
        page.drawn.cameOnScreen(in: parking)
    }

    /// Lays `page` out by its frame, at `size`. A page tab pins its page with constraints, and the page keeps that
    /// mode when it leaves the tab: with no constraint left, the layout pass where it waits gave it no size, it drew
    /// nothing there, and the frame its return owed stayed owed until its key (the same film).
    private func lay(_ page: PageWebView, at size: CGSize) {
        page.translatesAutoresizingMaskIntoConstraints = true
        page.autoresizingMask = []
        page.frame = NSRect(origin: .zero, size: size)
    }

    /// A page for the tab `key` that is in no tab's view: its own from before, the kept one, the one made ahead, or
    /// another tab's whose view is gone. Of the two that wait, the kept one unless only the other's paint stands.
    private func take(for key: String) -> PageWebView? {
        if let own = shown[key], own.superview == nil, !own.isClosed { return own }
        let waits = kept.flatMap { $0.isClosed || !($0.superview == nil || $0.superview === parking) ? nil : $0 }
        // Never the kept page while its paint is owed (a new size where it waits) and the other one's stands: the
        // key waits for no frame. The kept one stays kept, and is the next open's.
        if let page = waits, page.hasPainted || ahead?.hasPainted != true {
            kept = nil
            return page
        }
        if let page = ahead, pool?.showAhead(page) != false {
            ahead = nil
            return page
        }
        if let page = waits {
            kept = nil
            return page
        }
        guard let other = shown.first(where: { $0.value.superview == nil && !$0.value.isClosed }) else { return nil }
        shown[other.key] = nil
        return other.value
    }

    /// The pool dropped the page made ahead, or gave its host to another page's open: the next one is wanted.
    private func aheadDropped() {
        ahead?.removeFromSuperview()
        ahead = nil
        warm()
    }
}
