import AppKit
import CmuxNextBridge
import CmuxNextBrowser

/// Presentation, warm set and the content lifecycle of `TabContentCache`
/// (plans/cmux-next/tab-lifecycle.md).
///
/// The ledger says which pane presents a tab and whether it renders; each
/// rendering change becomes one `ContentLifecycle` event, and its effects
/// are applied here synchronously and in order. Nothing between an event
/// and its effects awaits, and the only asynchronous steps (a terminal
/// preview, a page being created or restored) come back with the token of
/// the effect that started them and are dropped when it is no longer
/// current. That is what keeps a late completion from hiding, showing or
/// reparenting the view of a newer selection.
extension TabContentCache {
    /// ``BrowserHibernation/batch(_:)`` when hibernation runs, else `body` as it is.
    func hibernationBatch(_ body: () -> Void) { if let hibernation { hibernation.batch(body) } else { body() } }

    // MARK: Presentation

    /// `presenter` shows `key` (its view is, or is about to be, in the
    /// presenter's hierarchy). Takes the surface from any previous presenter.
    func present(_ key: String, by presenter: any SurfacePresenter, presence: SurfacePresence) {
        let owner = ObjectIdentifier(presenter)
        presenters[owner] = WeakPresenter(value: presenter)
        withdrawnBy[key] = nil
        apply(ledger.present(key, by: owner, presence: presence))
    }

    /// `presenter` stopped showing `key`. Ignored when another presenter
    /// took it meanwhile (the tab moved there).
    func withdraw(_ key: String, by presenter: any SurfacePresenter) {
        if ledger.owner(of: key) == ObjectIdentifier(presenter) { withdrawnBy[key] = WeakPresenter(value: presenter) } // only its owner's withdraw counts: a closing pane still holds the release
        apply(ledger.withdraw(key, by: ObjectIdentifier(presenter)))
    }

    /// `presenter` scrolled on screen, into the keep-alive band, or away.
    func setPresence(_ presence: SurfacePresence, presenter: any SurfacePresenter) { apply(ledger.setPresence(presence, owner: ObjectIdentifier(presenter))) }

    /// `presenter` is going away.
    func removePresenter(_ presenter: any SurfacePresenter) {
        let owner = ObjectIdentifier(presenter)
        apply(ledger.removeOwner(owner))
        presenters[owner] = nil
    }

    /// The pane presenting `key`, if any.
    func presenter(of key: String) -> (any SurfacePresenter)? { ledger.owner(of: key).flatMap { presenters[$0]?.value } }

    /// A selection may have withdrawn the tab while its pane still keeps the view until first paint.
    func lastPresenter(of key: String) -> (any SurfacePresenter)? {
        presenter(of: key) ?? withdrawnBy[key]?.value
    }

    func isRendering(_ key: String) -> Bool { ledger.isRendering(key) }

    /// `key`'s content phase (`debug.surfaces`, hibernation, the tab strip).
    func phase(of key: String) -> ContentLifecycle<String>.Phase { lifecycle.phase(key) }

    // MARK: Warm set

    /// Applies a new warm set budget (memory pressure changed).
    func setWarmBudget(_ budget: WarmSetBudget) {
        guard budget != warmBudget else { return }
        evictsAtOnce = budget.terminalCapacity < warmBudget.terminalCapacity
        defer { evictsAtOnce = false }
        warmBudget = budget
        apply(ledger.setCapacity(budget.terminalCapacity))
    }

    func apply(_ effects: SurfaceLedger<String, ObjectIdentifier>.Effects) {
        guard !effects.isEmpty else { return }
        for displaced in effects.displaced { presenters[displaced.owner]?.value?.surfaceWasDisplaced(displaced.key) }
        for freed in effects.freed { presenters[freed.owner]?.value?.surfaceIsFree(freed.key) } // the pane it was taken from may show it again
        for (key, render) in effects.rendering.sorted(by: { !$0.value && $1.value }) {
            // Hides first, so a frame never shows two tabs of one pane.
            applyLifecycle(lifecycle.send(render ? .show(key) : .hide(key)))
        }
        for key in effects.evicted {
            if let entry = terminals.removeValue(forKey: key) { evict(entry, key: key) }
            applyLifecycle(lifecycle.send(.released(key)))
        }
        for displaced in effects.displaced where presenters[displaced.owner]?.value == nil { presenters[displaced.owner] = nil } // O(changed); removePresenter drops the rest
        presentationChanges.notify(changed: Set(effects.rendering.keys).union(effects.evicted).union(effects.displaced.map(\.key)))
    }

    /// Whether tab `key` holds memory here: a terminal surface or a live page (not a hibernated one).
    func holdsMemory(_ key: String) -> Bool {
        terminals[key] != nil || browsers[key].map { !($0.tab is HibernatedBrowserTab) } == true
    }

    /// The tabs of a hibernated workspace (plans/cmux-next/workspace-hibernation-DESIGN.md), after its
    /// panes left: terminal surfaces go now, pages are discarded after their own checks, chat pages
    /// go keeping their session.
    /// `byPerson`: the person's Hibernate Workspace (its pages never wake on a hover).
    func hibernateTabs(_ keys: [String], byPerson: Bool = false) {
        for key in keys {
            evictHiddenTerminal(key); lastFrames.stow(key) // its last frame goes to disk (TerminalDormantFrames)
            if browsers[key] != nil { hibernation?.hibernateForWorkspace(key, byPerson: byPerson) }
            hibernation?.agentPages?.pages.releaseForWorkspace(key)
        }
    }

    /// Destroys hidden terminal `key`'s surface now (its workspace hibernated); its last frame stays
    /// and it re-attaches from the terminal host's replay when shown. A presented one stays.
    func evictHiddenTerminal(_ key: String) {
        guard terminals[key] != nil else { return }
        apply(ledger.evictHidden(key))
    }

    /// A hidden terminal leaves the warm set: its last frame stays (no copy), then it closes.
    private func evict(_ entry: TerminalEntry, key: String) {
        lastFrames.evict(entry.session, key: key, capacity: warmBudget.terminalCapacity, atOnce: evictsAtOnce)
        entry.session.view.removeFromSuperview()
        entry.close()
    }

    // MARK: Lifecycle effects

    /// Content for `key` now exists: answers an outstanding `mount`.
    func contentDidMount(_ key: String) {
        // Created with no pane showing it (a tab opened in the background): live and hidden, so
        // hibernation may release it and its first show restores it.
        guard let token = pendingMounts.removeValue(forKey: key) else { takeTabVisibility(key); return applyLifecycle(lifecycle.send(.adopted(key))) }
        applyLifecycle(lifecycle.send(.mounted(key, token)))
    }

    func applyLifecycle(_ effects: [ContentLifecycle<String>.Effect]) {
        for effect in effects {
            switch effect {
            case .mount(let key, let token):
                trace(key, "mount \(token)")
                if hasContent(for: key) {
                    applyLifecycle(lifecycle.send(.mounted(key, token)))
                } else {
                    pendingMounts[key] = token
                }
            case .reveal(let key, let token):
                trace(key, "reveal \(token)")
                reveal(key)
            case .conceal(let key, let token):
                trace(key, "conceal \(token)")
                conceal(key, token: token)
            case .release(let key, let token):
                trace(key, "hibernate \(token)")
                hibernation?.release(key, token: token)
            case .restore(let key, let token):
                trace(key, "restore \(token)")
                hibernation?.restore(key, token: token)
            }
        }
    }

    /// A page put into a tab whose lifecycle already has a record: a replacement (`swapPage`,
    /// `replacePage`, a `reroute` between pages), a deferred page started (`startDeferred`) or a
    /// Chromium retry. The record's phase does not change, so no reveal or conceal follows and
    /// `.adopted` is ignored: the page takes the tab's visibility here (`shownPages`, which reveal
    /// and conceal keep whether or not the tab had a page then). A tab on screen shows it at once
    /// (a remote view tab's Connect starts its stream here), and a hidden tab's is hidden: a new
    /// Chromium page starts visible, and one put into a page area already hidden never gets the
    /// hide that conceals it, so it drew under the tab on screen (Leo, 2026-11-05: a Cloud chat's
    /// Claude sign-in page showing through the agent pane).
    private func takeTabVisibility(_ key: String) {
        guard lifecycle.phase(key) != .unmounted, let entry = browsers[key] else { return }
        entry.tab.setContentVisible(shownPages.contains(key))
    }

    private func reveal(_ key: String) {
        if let entry = terminals[key] {
            entry.session.isRenderingSuspended = false
            entry.io.setVisible(true)
            // A new session after an eviction shows its last frame until its content draws (one that
            // parsed its content while hidden draws it now: no hold).
            lastFrames.show(key, on: entry.session)
        }
        // Whether or not a page is in yet: a page put in later (`takeTabVisibility`) takes the
        // tab's visibility from here.
        shownPages.insert(key)
        if let entry = browsers[key] { entry.tab.setContentVisible(true) }
        hibernation?.tabDidShow(key)
    }

    private func conceal(_ key: String, token: ContentLifecycle<String>.Token) {
        onConceal?(key)
        if let entry = terminals[key] {
            terminalCards.willLeaveScreen(key, session: entry.session) // kept on disk for the cards after a relaunch (#56159); hover and drag render a live one on demand (`previewImage`)
            entry.session.isRenderingSuspended = true
            entry.io.setVisible(false)
        }
        let wasShown = shownPages.remove(key) != nil
        if let entry = browsers[key] {
            // Only a page that was on screen (one created or restored hidden has nothing worth a thumbnail), only when it navigated or loaded
            // since its last picture (a plain switch takes none), and never one the hide can leave unanswered (an in-tree page, `picturesAtHide`).
            if wasShown, entry.tab.picturesAtHide, !pagePictureIsCurrent(entry, key: key) {
                capturePagePreview(entry, key: key, token: token)
            }
            entry.tab.setContentVisible(false)
        }
        hibernation?.tabDidHide(key)
    }

    func trace(_ key: String, _ event: String) {
        InputJournal.shared.append(window: nil, .content(tab: key, event: event))
    }
}
