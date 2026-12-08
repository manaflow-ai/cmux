import CmuxNextBrowser
import CmuxNextHibernation
import os

extension BrowserHibernation {
    // MARK: Neighbors

    /// A pane's tab order or shown tab changed (a switch, reorder, close or
    /// new tab); `selected` is nil while the pane shows nothing or is parked.
    func paneDidChange(_ pane: ObjectIdentifier, order: [String], selected: String?) {
        neighbors.set(pane, order: order, selected: selected)
        refreshNeighbors()
    }

    /// The pane is gone: its tabs are no longer anyone's neighbors.
    func paneDidGo(_ pane: ObjectIdentifier) {
        neighbors.remove(pane)
        refreshNeighbors()
    }

    /// The pointer moved onto hidden tab `key` in a strip (nil: off every tab). It only records the
    /// tab (`HoverWakeGate`, off the main thread): the tab wakes once the pointer rested on it for the
    /// dwell, so a sweep across the strip wakes nothing (plans/cmux-next/hover-preload-DESIGN.md).
    func noteHover(_ key: String?) {
        tabHover.note(setting.wakesOnHover ? key.map { .tab($0) } : nil) // `browser.wakeTabsOnHover` off (the default): no target
    }

    /// The pointer moved onto the sidebar row of workspace `id` in `window` (nil: off every row). As for
    /// a tab: the row's pages wake only after the dwell.
    func noteWorkspaceHover(_ id: String?, window: String) {
        workspaceHover.note(setting.wakesOnHover ? id.map { .workspace($0, window: window) } : nil)
    }

    /// The dwell held: wake what the click would show, at most `hoverBudget.pages` pages. A frozen page
    /// thaws (one message); a hibernated one restores in the background. At most
    /// `HoverWakeBudget.inFlight` hover-restored pages live at once: a newer intent discards the oldest
    /// (Chrome's hover prerenders, first in first out). Each stays awake `hoverGrace` seconds.
    func hoverIntent(_ target: HoverWakeTarget) {
        guard let cache else { return }
        let budget = hoverBudget
        guard budget.pages > 0 else { return }
        let keys = target.pages(workspaceTabs)
        let hidden = Array(keys.filter { cache.browsers[$0] != nil && cache.lifecycle.phase($0) != .mountedVisible }.prefix(budget.pages))
        guard !hidden.isEmpty else { return }
        let now = self.now()
        let wanted = hidden.filter { cache.lifecycle.phase($0) == .hibernated && mayPrewarmRestore($0, hover: true) }
        // The newer intent replaces the older: the oldest hover restores go back to make room.
        for key in hoverRestores.retire(keeping: Set(hidden), room: HoverWakeBudget.inFlight - wanted.count) {
            history.hoveredAt[key] = nil
            prepare(key, cause: "hover-replaced")
        }
        var restores = budget.restores(wanted: wanted.count, loading: hoverRestores.loading(excluding: hidden))
        for key in hidden {
            history.hoveredAt[key] = now
            if wanted.contains(key) {
                guard restores > 0 else { continue }
                restores -= 1
            }
            warm(key, cause: target.cause, hover: true)
        }
        replan()
    }

    /// A hover-restored page's load ended (or did not within its bound): it no longer counts as in flight.
    func hoverLoadEnded(_ key: String) {
        hoverRestores.loaded(key)
    }

    /// How many pages one hover may wake now (memory pressure and Low Power Mode lower it).
    /// None unless `browser.wakeTabsOnHover` (off by default); `browser.keepNeighborTabsAwake` 0 turns it off too.
    var hoverBudget: HoverWakeBudget {
        HoverWakeBudget(pressure: pressure, lowPower: lowPower.isEnabled, enabled: setting.wakesOnHover && setting.neighborRadius > 0)
    }

    /// Recomputes the awake neighbors; a new neighbor wakes now (thaws, or
    /// restores in the background), and one that stops being a neighbor
    /// starts its hidden clock again, so it sleeps `freezeSeconds` later.
    func refreshNeighbors(replans: Bool = true) {
        guard let cache else { return }
        let next = neighbors.awake(radius: neighborRadius).filter { cache.browsers[$0] != nil }
        guard next != awakeNeighbors else { return }
        let left = awakeNeighbors.subtracting(next)
        let joined = next.subtracting(awakeNeighbors)
        awakeNeighbors = next
        let now = self.now()
        for key in left where cache.lifecycle.phase(key) == .mountedHidden {
            history.hiddenAt[key] = now
            if exemptions[key] == .neighbor { exemptions[key] = nil }
        }
        for key in joined { warm(key, cause: "neighbor") }
        if replans { replan() }
    }

    /// Wakes a hidden page early: thaws a frozen one, and restores a hibernated one in the
    /// background (the lifecycle keeps it hidden until selected) only when `mayPrewarmRestore`.
    /// A page a `hover` restores is discarded again when its grace ends still hidden.
    private func warm(_ key: String, cause: String, hover: Bool = false) {
        guard let cache else { return }
        thaw(key, prewarm: true)
        guard cache.lifecycle.phase(key) == .hibernated else { return }
        guard mayPrewarmRestore(key, hover: hover) else {
            cache.trace(key, "prewarm restore skipped (\(cause))")
            return
        }
        // A restore loads the page again: logged with its cause, as every non-user reload is.
        logger.notice("prewarm restore \(key, privacy: .public) cause=\(cause, privacy: .public)")
        prewarmCauses[key] = cause
        if hover { hoverRestores.restored(key) }
        cache.applyLifecycle(cache.lifecycle.send(.wake(key)))
        prewarmedCount += 1
        cache.trace(key, "prewarmed (restore)")
    }

    /// Whether a neighbor or hover may restore hibernated page `key` before it shows. A restore
    /// reloads the page, so a page the person discarded (Hibernate Tab) restores only when shown or
    /// woken, and with no `browser.hibernation` written (no automatic discards) no discarded page
    /// restores early, except on a `hover` a page its workspace's hibernation discarded: it reloads on
    /// the click anyway, and the grace discards it again (plans/cmux-next/hover-preload-DESIGN.md).
    func mayPrewarmRestore(_ key: String, hover: Bool = false) -> Bool {
        setting.isEnabled && !discardedByUser.contains(key) && (setting.discardsAutomatically || hover && workspaceDue.contains(key))
    }

    /// Seconds until the hover grace of `key` ends; nil when it is not hovered (or it ended).
    func hoverLeft(_ key: String, now: ContinuousClock.Instant) -> Double? {
        guard let at = history.hoveredAt[key] else { return nil }
        let left = Self.hoverGrace - (now - at).seconds
        if left > 0, hoverBudget.pages > 0 { return left }
        history.hoveredAt[key] = nil
        return nil
    }

    // MARK: Planning

    /// Hibernates every due page and arms one deadline for the next. `freezeOnly` plans the
    /// freezes alone (a probe that kept a page: planning its discard again would ask it at once).
    func replan(freezeOnly: Bool = false) {
        guard let cache else { return }
        let now = self.now()
        var graceEnds: Double?
        let candidates = cache.lifecycle.keys(in: .mountedHidden).compactMap { key -> HibernationPlanner.Candidate? in
            guard let at = history.hiddenAt[key], !probing.contains(key), let entry = cache.browsers[key] else { return nil }
            // Beside a shown tab or just hovered: stays awake for an instant switch.
            if awakeNeighbors.contains(key) {
                exemptions[key] = .neighbor
                return nil
            }
            if let left = hoverLeft(key, now: now) {
                exemptions[key] = .neighbor
                graceEnds = min(graceEnds ?? left, left)
                return nil
            }
            if exemptions[key] == .neighbor { exemptions[key] = nil }
            if let used = history.agentUsedAt[key] {
                let left = Self.agentGrace - (now - used).seconds
                if left > 0, setting.isEnabled {
                    exemptions[key] = .agentDriving
                    graceEnds = min(graceEnds ?? left, left)
                    return nil
                }
                history.agentUsedAt[key] = nil
                if exemptions[key] == .agentDriving { exemptions[key] = nil }
            }
            // A hover restored it and its grace ended unseen: it goes back through the same probe as every
            // discard. It stays a hover restore until that ends (discarded, shown, or kept by its own page).
            // Only while a discard can go through (the gate `discardCheck` applies), so a kept page is not
            // probed again on every replan.
            let mayDiscard = !leased.contains(key) && setting.isEnabled && (HibernationPlanner.discardsOnItsOwn(setting, agentOpened: cache.agentMarks.opened.contains(key)) || workspaceDue.contains(key))
            if hoverRestores.graceEnded(key, mayDiscard: mayDiscard), prepare(key, cause: "hover-grace") { return nil }
            var facts = candidate(key, entry: entry, hiddenFor: (now - at).seconds, now: now)
            if let kept = history.probeKeptAt[key] {
                if (now - kept).seconds < Self.keptBackoff { facts.recentlyKept = true } else { history.probeKeptAt[key] = nil }
            }
            return facts
        }
        guard !freezeOnly else { return replanFreeze(candidates) }
        let plan = HibernationPlanner.plan(setting, pressure: pressure, candidates: candidates)
        exemptions.merge(plan.exemptions) { $1 }
        if !plan.due.isEmpty { refreshMemoryIfNeeded() }
        for key in plan.due {
            let hiddenFor = history.hiddenAt[key].map { Int((now - $0).seconds) } ?? 0
            prepare(key, cause: pressure == .normal ? "timeout hidden=\(hiddenFor)s" : "memory-pressure=\(pressure.rawValue) hidden=\(hiddenFor)s")
        }
        if let next = [plan.nextCheck, graceEnds].compactMap(\.self).min() {
            deadline.schedule(after: .milliseconds(Int64(next * 1000) + 50)) { @MainActor [weak self] in self?.replan() }
        } else {
            deadline.cancel()
        }
        replanFreeze(candidates)
    }

    // MARK: Freeze

    /// Freezes every hidden page past `freezeSeconds` and arms one deadline
    /// for the next (`HibernationPlanner.freezePlan`). Events only, as for hibernation.
    private func replanFreeze(_ hidden: [HibernationPlanner.Candidate]) {
        guard let cache else { return }
        let now = self.now()
        let threshold = setting.freezeSeconds
        var recheck: Double?
        let candidates = hidden.filter { candidate in
            guard !frozen.contains(candidate.key), !freezeProbing.contains(candidate.key),
                  let tab = cache.browsers[candidate.key]?.tab, let page = freezer(tab), !page.freezeDropsExtensionEvents else { return false }
            if let kept = history.freezeKeptAt[candidate.key], let threshold {
                let left = threshold - (now - kept).seconds
                if left > 0 { recheck = min(recheck ?? left, left); return false }
                history.freezeKeptAt[candidate.key] = nil
            }
            return true
        }
        let plan = HibernationPlanner.freezePlan(setting, candidates: candidates)
        for key in plan.due { freeze(key) }
        if let next = [plan.nextCheck, recheck].compactMap(\.self).min() {
            freezeDeadline.schedule(after: .milliseconds(Int64(next * 1000) + 50)) { @MainActor [weak self] in self?.replan() }
        } else {
            freezeDeadline.cancel()
        }
    }

    /// Asks the page for playing media, Web Audio, capture, WebRTC and open devices, then freezes it
    /// if it is still the same hidden page. A page that plays, or that still gets the
    /// benefit of the doubt (`PageProbeHistory`), stays awake and is asked again after
    /// `freezeSeconds`.
    private func freeze(_ key: String) {
        guard let cache, let tab = cache.browsers[key]?.tab, let page = freezer(tab),
              let generation = cache.lifecycle.record(key)?.generation, freezeProbing.insert(key).inserted else { return }
        let limit = pageDeadline
        Task { @MainActor [weak self] in
            let probe = await Self.probe(tab, within: limit)
            guard let self, let cache = self.cache else { return }
            self.freezeProbing.remove(key)
            guard cache.browsers[key]?.tab === tab, cache.lifecycle.record(key)?.generation == generation,
                  cache.lifecycle.phase(key) == .mountedHidden, self.history.hiddenAt[key] != nil else {
                // Shown and hidden again while it was asked: that hide's replan skipped it (it was
                // being probed), so plan again for a page still hidden, or it never freezes.
                if cache.lifecycle.phase(key) == .mountedHidden { self.replan() }
                return
            }
            // An agent called it, or it became a neighbor (or was hovered) while the probe ran.
            guard self.mayFreeze(key) else { return }
            let doubted = self.history.probeHistory.record(probe, for: key, step: .freeze)
            if probe.stopsWhenFrozen || doubted {
                self.history.freezeKeptAt[key] = self.now()
                self.replan()
                return
            }
            self.freeze(key, page)
        }
    }

    /// No agent called the hidden page within `agentGrace` or holds its lease, and it is no
    /// neighbor or hovered tab.
    private func mayFreeze(_ key: String) -> Bool {
        if let used = history.agentUsedAt[key], (now() - used).seconds < Self.agentGrace { return false }
        // An agent holds its lease: its next call would wait on a thaw.
        if leased.contains(key) { return false }
        return !awakeNeighbors.contains(key) && hoverLeft(key, now: now()) == nil
    }

    private func freeze(_ key: String, _ page: any BrowserFreezing) {
        // The engine refuses a page it still counts visible: it stays awake and is asked again
        // after `freezeSeconds` (a hidden page's visibility reaches the engine within a frame).
        guard page.setFrozen(true) else {
            history.freezeKeptAt[key] = now()
            cache?.trace(key, "freeze refused")
            replan()
            return
        }
        frozen.insert(key)
        (page as? any BrowserFreezeReporting)?.onFrozenPageChange = { [weak self] change in self?.frozenPageChanged(key, change) }
        cache?.trace(key, "frozen")
    }

    /// Woken by a command (issue 51079): asked again after `freezeSeconds`. Lost (#44019): discarded, restored when shown.
    private func frozenPageChanged(_ key: String, _ change: BrowserFrozenPageChange) {
        guard change == .lost else { if frozen.remove(key) != nil { history.freezeKeptAt[key] = now(); replan() }; return }
        guard frozen.remove(key) != nil, let cache, cache.lifecycle.phase(key) == .mountedHidden, !probing.contains(key),
              let state = (cache.browsers[key]?.tab as? any BrowserHibernationSource)?.hibernationState() else { return }
        prepared[key] = (state, nil, "frozen-page-lost")
        discardedByUser.remove(key)
        cache.applyLifecycle(cache.lifecycle.send(.hibernate(key)))
    }

    /// Thaws a frozen page (shown, driven by an agent, about to hibernate, or
    /// woken early as a neighbor or hovered tab: `prewarm`).
    func thaw(_ key: String, prewarm: Bool = false) {
        guard frozen.remove(key) != nil else { return }
        if let tab = cache?.browsers[key]?.tab { freezer(tab)?.setFrozen(false) }
        if prewarm { prewarmedCount += 1 }
        cache?.trace(key, prewarm ? "prewarmed (thaw)" : "thawed")
    }

    func candidate(_ key: String, entry: BrowserEntry, hiddenFor: Double, now: ContinuousClock.Instant) -> HibernationPlanner.Candidate {
        let tab = entry.tab
        let capturing = (tab as? any PageInfoProviding).map { !$0.pageInfoInUse.union($0.pageInfoActivity.inUse).isEmpty } ?? false
        var candidate = HibernationPlanner.Candidate(
            key: key, hiddenFor: hiddenFor, host: tab.state.url?.host(), isPinned: isPinned(key),
            hasDevTools: (tab as? any BrowserDevToolsHosting)?.devTools.isOpen ?? false, isCapturing: capturing,
            // A page whose renderer ended shows the crash notice until the person reloads it: a
            // discard would drop the notice and its restore would load the page by itself.
            canRestore: tab.state.processExit == nil && ((tab as? any BrowserHibernationSource)?.supportsHibernation ?? false),
            showsFormSubmission: (tab as? any BrowserHibernationSource)?.showsFormSubmission ?? false, agentOpened: cache?.agentMarks.opened.contains(key) ?? false
        )
        candidate.recentFocusCount = recentFocusCount(key, now: now)
        candidate.memoryBytes = memoryBytes[key]
        candidate.isDownloading = isDownloading(key)
        candidate.hasAgentLease = leased.contains(key)
        candidate.allowsNotifications = (tab as? any BrowserHibernationSource)?.allowsNotifications ?? false
        return candidate
    }

}
