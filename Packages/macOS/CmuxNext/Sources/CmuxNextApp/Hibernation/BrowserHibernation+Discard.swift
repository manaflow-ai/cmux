import AppKit
import CmuxNextBridge
import CmuxNextBrowser
import CmuxNextControl
import CmuxNextHibernation
import os

extension BrowserHibernation {
    // MARK: Hibernate

    /// The user's Hibernate Tab action: a hidden page hibernates now unless
    /// its engine cannot restore it. Returns why not, or nil when it started.
    func hibernateNow(_ key: String) -> HibernationPlanner.Exemption? {
        guard let cache, let entry = cache.browsers[key], cache.lifecycle.phase(key) == .mountedHidden else { return .disabled }
        let facts = candidate(key, entry: entry, hiddenFor: 0, now: now())
        guard facts.canRestore else { return .unsupported }
        // An agent holds its lease: its next call would find no page.
        guard !facts.hasAgentLease else { exemptions[key] = .agentLease; return .agentLease }
        guard !facts.showsFormSubmission else { exemptions[key] = .formSubmission; return .formSubmission }
        prepare(key, user: true, cause: "user")
        return nil
    }

    /// Its workspace hibernates (plans/cmux-next/workspace-hibernation-DESIGN.md): hidden page `key`
    /// is discarded unless the page check keeps it (edited fields, media, capture, a device, a
    /// `beforeunload` handler, an agent lease) or cmux.json turned `browser.hibernation` off. Unlike
    /// the timeout this runs without `browser.hibernation` set: the person's workspace setting asked.
    /// Returns why not, or nil when it started.
    /// `byPerson`: the person's Hibernate Workspace; like Hibernate Tab, its pages then restore only when
    /// shown or woken, never on a hover.
    @discardableResult
    func hibernateForWorkspace(_ key: String, byPerson: Bool = false) -> HibernationPlanner.Exemption? {
        guard let cache, let entry = cache.browsers[key] else { noteWorkspacePage("no_page"); return .disabled }
        guard !(entry.tab is HibernatedBrowserTab) else { noteWorkspacePage("already_hibernated"); return .disabled }
        let phase = cache.lifecycle.phase(key)
        guard phase == .mountedHidden else { noteWorkspacePage("phase_\(phase.rawValue)"); return .disabled }
        // What keeps a page from the timeout keeps it here: a pinned tab, an excluded site, DevTools,
        // capture, a download, a form result, an agent lease, an engine that cannot restore it.
        let facts = candidate(key, entry: entry, hiddenFor: 0, now: now())
        if let kept = HibernationPlanner.exemption(facts, setting: setting) {
            exemptions[key] = kept
            noteWorkspacePage("kept_\(kept.rawValue)")
            return kept
        }
        workspaceDue.insert(key)
        if !prepare(key, cause: byPerson ? "workspace-person" : "workspace-idle") { noteWorkspacePage("not_prepared") }
        return nil
    }

    /// Probes the page, captures its history and snapshot, then hibernates
    /// it if it is still hidden with the same generation.
    @discardableResult
    func prepare(_ key: String, user: Bool = false, cause: String) -> Bool {
        guard let cache, let entry = cache.browsers[key], let source = entry.tab as? any BrowserHibernationSource,
              let generation = cache.lifecycle.record(key)?.generation, probing.insert(key).inserted else { return false }
        let tab = entry.tab
        // The probe and the history capture run script: a frozen page runs none.
        thaw(key)
        let limit = pageDeadline
        Task { @MainActor [weak self] in
            // The person's Hibernate Tab asks the page nothing (only a form result keeps it).
            var exemption: HibernationPlanner.Exemption?
            var mayAsk = false
            if user {
                exemption = source.showsFormSubmission ? .formSubmission : nil
            } else {
                let probe = await Self.probe(tab, within: limit)
                // The freeze probe counts the misses (it runs beside this one and refreezes the
                // page); this one records an answer only.
                let doubted = probe.answered ? self?.history.probeHistory.record(probe, for: key) ?? false : self?.history.probeHistory.doubted(key) ?? true
                exemption = probe.keepReason(pressure: self?.pressure ?? .normal, doubted: doubted,
                                             showsFormSubmission: source.showsFormSubmission)
                mayAsk = probe.unloadHandler
            }
            // A page that stays needs no picture (each replan probes it again).
            let snapshot = exemption == nil ? await self?.snapshot(tab, key: key) : nil
            guard let self else { return }
            // The page's beforeunload handlers run last, only when nothing else keeps it, still hidden
            // and about to go, and at most once while it stays hidden (`askedBeforeUnload`).
            if exemption == nil, mayAsk, self.discardCheck(key, tab: tab, generation: generation, user: user) == .go {
                exemption = await self.asksBeforeUnload(key, tab) ? .beforeUnload : nil
            }
            guard let cache = self.cache else { return }
            self.probing.remove(key)
            switch self.discardCheck(key, tab: tab, generation: generation, user: user) {
            case .stale:
                cache.trace(key, "hibernate probe dropped (stale)")
                if self.workspaceDue.contains(key) { self.noteWorkspacePage("stale") }
                // The probe thawed the page, and a hide meanwhile (shown, then hidden again) replanned
                // without it: plan again so a page still hidden freezes.
                self.replan()
                return
            case .keep(let reason):
                // The page's own answer (form input, audio) is the reason it reports, else why the
                // check kept it.
                self.exemptions[key] = exemption ?? reason
                if self.workspaceDue.contains(key) { self.noteWorkspacePage("kept_\((exemption ?? reason).rawValue)") }
                if exemption != nil { self.history.probeKeptAt[key] = self.now() }
                // A hover's discard kept for a reason other than a new hover: no longer a hover restore
                // to send back, so the replan below does not probe it again (no probe loop).
                if cause.hasPrefix("hover"), reason != .neighbor { self.hoverRestores.drop(key) }
                // The probe thawed the page and the replans meanwhile skipped it: plan again so it
                // freezes. No `.keep` reason (neighbor, hover, agent grace, the setting) makes it due.
                self.replan()
                return
            case .go:
                break
            }
            if let exemption {
                self.hoverRestores.drop(key) // its own page keeps it: the normal policy decides from here
                self.exemptions[key] = exemption
                if self.workspaceDue.contains(key) { self.noteWorkspacePage("kept_\(exemption.rawValue)") }
                self.history.probeKeptAt[key] = self.now()
                // The probe thawed it and the replans meanwhile skipped it: its freeze is planned
                // again (not its discard, which would ask the page again at once).
                self.replan(freezeOnly: true)
                return
            }
            // Its renderer ended while the probe ran: it keeps the crash notice.
            guard tab.state.processExit == nil, let state = source.hibernationState() else {
                self.exemptions[key] = .unsupported
                if self.workspaceDue.contains(key) { self.noteWorkspacePage("no_restore_state") }
                return
            }
            if self.workspaceDue.contains(key) { self.noteWorkspacePage("discarding") }
            self.prepared[key] = (state, snapshot, cause)
            // The person's Hibernate Tab or Hibernate Workspace: it restores only when shown or woken.
            if user || cause == "workspace-person" { self.discardedByUser.insert(key) } else { self.discardedByUser.remove(key) }
            cache.applyLifecycle(cache.lifecycle.send(.hibernate(key)))
        }
        return true
    }

    private func noteWorkspacePage(_ outcome: String) {
        workspacePageOutcomes[outcome, default: 0] += 1
    }

    /// The `release` effect: swaps the page for a `HibernatedBrowserTab`
    /// holding its history, and closes the engine page. Its snapshot lives in `snapshots` only (a
    /// file on disk); the placeholder asks the store for it when a pane shows it.
    func release(_ key: String, token: ContentLifecycle<String>.Token) {
        guard let cache, let entry = cache.browsers[key], let saved = prepared.removeValue(forKey: key) else {
            logger.error("hibernate \(key, privacy: .public): nothing prepared")
            return
        }
        let page = entry.tab
        let placeholder = HibernatedBrowserTab(
            id: page.id, engine: page.engineKind, profile: page.profileID, state: page.state,
            favicon: page.favicon, restoreState: saved.state, snapshotPointSize: page.contentView.bounds.size,
            pageChromeARGB: page.pageChromeARGB ?? entry.state.lastSiteChromeARGB,
            siteChrome: cache.cef.stores.siteChrome,
            snapshot: { [weak self] in self?.snapshots.image(for: key) }
        )
        placeholder.onWake = { [weak self] wake in self?.wakeForNavigation(key, wake) }
        if let snapshot = saved.snapshot { snapshots.insert(snapshot, for: key); cache.keepFrameOnDisk(snapshot.image, for: key) } // also the phones' picture (a page never shown sent none), and on disk for the next run's card
        cache.swapPage(key, with: placeholder)
        cache.dormantTabs.set(key, true)
        history.hiddenAt[key] = nil
        exemptions[key] = nil // a probe that kept the page before no longer applies (`debug.surfaces`)
        hoverRestores.drop(key)
        hibernatedCount += 1
        // Notice, not info: the field log keeps it, so a page that reloads on its next show can be traced.
        logger.notice("discarded \(key, privacy: .public) cause=\(saved.cause, privacy: .public) \(token.description, privacy: .public); it reloads from its saved history when it wakes")
    }

    /// Whether hidden page `key` may still be discarded, checked again after each await of `prepare`:
    /// `.stale` when it is no longer this hidden page (shown, hidden again or closed); `.keep` when it
    /// became a neighbor, was hovered, an agent called it while the probe ran, or the setting no
    /// longer discards on its own (the person's Hibernate Tab, `user`, still applies to those).
    private func discardCheck(_ key: String, tab: any BrowserTab, generation: UInt64, user: Bool) -> DiscardCheck {
        guard let cache, cache.browsers[key]?.tab === tab, cache.lifecycle.record(key)?.generation == generation,
              cache.lifecycle.phase(key) == .mountedHidden else { return .stale }
        // An agent took the page's lease while the probe ran (`noteLease` skips a probing page's
        // plan): a leased page is never discarded, not even by Hibernate Tab.
        if leased.contains(key) { return .keep(.agentLease) }
        if user { return .go }
        // Beside a shown tab or hovered again while the probe ran: kept, whatever the cause.
        if awakeNeighbors.contains(key) || hoverLeft(key, now: now()) != nil { return .keep(.neighbor) }
        // Its workspace hibernates: the page's own answers above decided; the timeout's setting does not.
        if workspaceDue.contains(key) { return setting.isEnabled ? .go : .keep(.disabled) }
        // The setting changed while the probe ran: an automatic discard started under a timeout
        // the person has since removed (or turned off) does not happen.
        if !setting.isEnabled { return .keep(.disabled) }
        if !HibernationPlanner.discardsOnItsOwn(setting, agentOpened: cache.agentMarks.opened.contains(key)) { return .keep(.keepsState) }
        if let used = history.agentUsedAt[key], (now() - used).seconds < Self.agentGrace { return .keep(.agentDriving) }
        return .go
    }

    private enum DiscardCheck: Equatable {
        case go, stale
        case keep(HibernationPlanner.Exemption)
    }

    /// Whether hidden page `key` would ask before it unloads (`BrowserTab.asksBeforeUnload()`): runs
    /// its handlers once per hidden period; a page that asked, or could not be asked, stays.
    private func asksBeforeUnload(_ key: String, _ tab: any BrowserTab) async -> Bool {
        if askedBeforeUnload.contains(key) { return true }
        let asks = (try? await ControlDeadline.shared.run(method: "hibernation.beforeunload", deadline: .now + pageDeadline) { @MainActor in
            try await tab.asksBeforeUnload()
        }) ?? true
        if asks { askedBeforeUnload.insert(key) }
        return asks
    }

    // MARK: Probe

    /// Asks hidden page `tab` what it does (`PageProbe`). Runs no page code: whether a `beforeunload`
    /// handler would ask is learned only right before a discard (`asksBeforeUnload`).
    static func probe(_ tab: any BrowserTab, within limit: Duration = .seconds(2)) async -> PageProbe {
        do {
            let (value, busy) = try await ControlDeadline.shared.run(method: "hibernation.probe", deadline: .now + limit) { @MainActor in
                (try await tab.evaluate(BrowserPageBusy.fieldProbeScript, world: .isolated, gesture: .cmux), try await tab.pageBusy())
            }
            guard case .string(let json) = value, let data = json.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Bool] else { return unanswered(tab) }
            // The recorder knows the person's edits (`BrowserPageBusy`); a page loaded before it compares every field.
            return PageProbe(playingMedia: PageProbe.tabPlays(tab.state.media, muted: tab.state.isAudioMuted) || (object["media"] ?? true), mediaSession: PageProbe.resumable(tab.state.media), editedForm: busy.editedForm ?? object["form"] ?? true,
                             mediaPlays: PageProbe.plays(tab.state.media) || (object["plays"] ?? false), capturing: busy.capturing, webAudio: busy.audio, beforeUnload: busy.beforeUnload,
                             unloadHandler: busy.unloadHandler, webRTC: busy.webRTC,
                             connectedDevice: busy.connectedDevice, unreadableFrame: busy.unreadableFrame)
        } catch {
            return unanswered(tab)
        }
    }

    /// A page that did not answer (`PageProbe.unanswered`).
    static func unanswered(_ tab: any BrowserTab) -> PageProbe { .unanswered(media: tab.state.media, muted: tab.state.isAudioMuted) }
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
