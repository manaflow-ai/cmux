import CmuxNextDaemon
import CmuxNextDesign

/// Where a page's new tab goes, in Chrome's order (cx-d0d.19,
/// plans/cmux-next/browser-parity.md Rank 1). This is Chromium's
/// `TabStripModel` opener model, rule for rule:
///
/// - Every link tab records its opener (`TabModel::opener`).
/// - A foreground tab goes right after the opener and first forgets every
///   relation (`ForgetAllOpeners`), then records its own.
/// - A background tab goes after the run of the opener's descendants
///   (children, grandchildren...) that directly follows the opener; the run
///   ends at the first tab outside the family, pinned tabs skipped
///   (`GetIndexOfLastWebContentsOpenedBy`). No run: right after the opener.
/// - A tab that leaves the pane hands its children its own opener
///   (`FixOpeners`).
/// - A user switch between tabs that are not opener and child or siblings
///   (two tabs with the same opener; no opener is not one) forgets every
///   relation (`SetSelection` with a user gesture), and so
///   does a typed navigation (`TabNavigating`), except a new tab page at the
///   end of the strip.
///
/// The daemon commits the tab in the slot (`frontend-browser-insert-after-v1`);
/// this type only names it. Placements for one opener run one at a time:
/// the next slot depends on the tab the previous one made, and the caller's
/// `create` returns only once the store shows that tab
/// (`BrowserTabService.settled`).
final class BrowserTabOpeners {
    /// Each link tab's opener, by surface.
    private(set) var openerOf: [SurfaceID: SurfaceID] = [:]
    /// The placement each opener's next one waits for.
    private var queue: [SurfaceID: Task<SurfaceID, any Error>] = [:]
    /// A page's new tab exists (child, opener): the browser host reports it
    /// as `tab.created`, so an agent driving the opener sees its popup.
    var onChildPlaced: ((SurfaceID, SurfaceID) -> Void)?
    /// Runs first for each placed child (child, opener, in the foreground): the App marks the
    /// child agent-driven when its opener is, and a foreground one ends its pane's close relations (`BrowserPageRequests`).
    var inheritsFromOpener: ((SurfaceID, SurfaceID, Bool) -> Void)?

    /// Places a stand-in synchronously in Chrome's slot and records its opener so rapid link opens chain in order.
    func standInSlot(after opener: SurfaceID, foreground: Bool, provisional: SurfaceID, in pane: PaneModel) -> SurfaceID {
        let after = foreground ? opener : slot(after: opener, in: pane.tabs.map(\.surface), pinned: Set(pane.tabs.filter(\.pinned).map(\.surface)))
        if foreground { forgetAll() }
        if provisional != opener { openerOf[provisional] = opener }
        return after
    }
    /// Drops a cancelled or failed stand-in from the opener tree, handing any children its own opener.
    func forgetStandIn(_ standIn: SurfaceID) {
        let parent = openerOf.removeValue(forKey: standIn)
        for (child, current) in openerOf where current == standIn { openerOf[child] = parent }
    }
    /// A page's new tab in `pane`: `create(nil)` without an opener; with one, in Chrome's slot, returning once settled.
    func open(_ opener: SurfaceID?, foreground: Bool, in pane: PaneModel, browserTabs: BrowserTabService, replacing standIn: SurfaceID? = nil,
              create: @escaping @MainActor (_ after: SurfaceID?) async throws -> SurfaceID) async throws -> SurfaceID {
        guard let opener else { return try await create(nil) }
        let daemon = browserTabs.daemonForPane(pane)
        return try await place(opener: opener, foreground: foreground, replacing: standIn,
                               order: { [weak pane] in pane?.tabs.map(\.surface) ?? [] },
                               pinned: { [weak pane] in Set(pane?.tabs.filter(\.pinned).map(\.surface) ?? []) }) { after in
            let surface = try await create(after); await browserTabs.settled(daemon); return surface
        }
    }
    /// Creates the opener's new tab through `create(after)` in Chrome's slot and records the opener.
    func place(opener: SurfaceID, foreground: Bool, replacing standIn: SurfaceID? = nil, order: @escaping @MainActor () -> [SurfaceID],
               pinned: @escaping @MainActor () -> Set<SurfaceID> = { [] },
               create: @escaping @MainActor (_ after: SurfaceID) async throws -> SurfaceID) async throws -> SurfaceID {
        let previous = queue[opener]
        let placing = Task { [weak self] () async throws -> SurfaceID in
            _ = try? await previous?.value
            guard let self else { throw CancellationError() }
            let after = foreground ? opener : self.slot(after: opener, in: order(), pinned: pinned(), daemonOnly: true)
            let child: SurfaceID
            do { child = try await create(after) } catch { if let standIn { self.forgetStandIn(standIn) }; throw error }
            if foreground, standIn == nil { self.forgetAll() }
            if let standIn { self.rekey(standIn, to: child) }
            if child != opener { self.openerOf[child] = opener; self.inheritsFromOpener?(child, opener, foreground); self.onChildPlaced?(child, opener) }
            return child
        }
        queue[opener] = placing
        defer { if queue[opener] == placing { queue[opener] = nil } }
        return try await placing.value
    }
    private func rekey(_ standIn: SurfaceID, to real: SurfaceID) {
        let parent = openerOf.removeValue(forKey: standIn)
        if let parent, real != parent { openerOf[real] = parent }
        for (child, current) in openerOf where current == standIn { openerOf[child] = real }
    }
    /// The tab a background child goes after (`daemonOnly`: never returns a provisional surface to send to the daemon).
    func slot(after opener: SurfaceID, in order: [SurfaceID], pinned: Set<SurfaceID> = [], daemonOnly: Bool = false) -> SurfaceID {
        reconcile(with: order)
        let scan = daemonOnly ? order.filter { !ProvisionalTab.isProvisional(surface: $0) } : order
        guard let start = scan.firstIndex(of: opener) else { return opener }
        var family: Set<SurfaceID> = [opener], last: SurfaceID?
        for tab in scan[scan.index(after: start)...] {
            guard let parent = openerOf[tab], family.contains(parent) else { if pinned.contains(tab) { continue }; break }
            family.insert(tab); last = tab
        }
        return last ?? opener
    }

    /// The user moved from tab `old` to tab `new` in a pane: every relation
    /// is forgotten unless one is the other's opener or both share one.
    /// Two tabs without an opener are not siblings: moving between them
    /// forgets too, so a page's next background tab goes right of it.
    func userActivated(from old: SurfaceID?, to new: SurfaceID?) {
        let oldOpener = old.flatMap { openerOf[$0] }
        let newOpener = new.flatMap { openerOf[$0] }
        let siblings = oldOpener != nil && oldOpener == newOpener
        let openerAndChild = (old != nil && newOpener == old) || (new != nil && oldOpener == new)
        if !siblings && !openerAndChild { forgetAll() }
    }

    /// A tab navigated by a typed URL: the user starts another task, so
    /// every relation is forgotten, except in a new tab page that is the
    /// last tab of its pane (a quick look-up keeps them for one navigation).
    func typedNavigation(onNewTabPageAtEnd: Bool) {
        if !onNewTabPageAtEnd { forgetAll() }
    }

    func forgetAll() {
        openerOf.removeAll()
    }

    /// A foreground page tab (the GitHub page) a link made outside ``place``: Chrome's foreground rule (its next link tab goes beside it).
    func adopt(_ child: SurfaceID, opener: SurfaceID) {
        forgetAll()
        openerOf[child] = opener
    }

    /// Tabs the pane no longer shows (closed, moved away) leave the tree;
    /// their children take their opener (`FixOpeners`).
    private func reconcile(with order: [SurfaceID]) {
        openerOf = FocusAfterClose.liveOpeners(openerOf, among: order)
    }
}
