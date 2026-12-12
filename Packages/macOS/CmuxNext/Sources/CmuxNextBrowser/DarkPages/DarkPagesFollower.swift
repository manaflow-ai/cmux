import AppKit
import CmuxNextBrowserCore
import Foundation

/// One browser chrome's side of Dark Pages (modeled on ``SiteZoomFollower``): watches the bound
/// tab's committed document counter, navigation phase, URL, and agent-driven state via
/// `ObservationLoop` (no polling), and applies or disables Dark Reader in the tab's isolated
/// script world on commit, load completion, tab switch, agent takeover, or Page Info toggle.
@MainActor
final class DarkPagesFollower {
    private(set) var store: DarkPagesStore? {
        didSet {
            if store !== oldValue { observeStore() }
        }
    }
    private weak var tab: (any BrowserTab)?
    private var loop: ObservationLoop?
    private var applyTask: Task<Void, Never>?
    private var lastCommits: Int?
    private var lastPhase: BrowserLoadPhase?
    private var lastAppliedHost: String?
    private var lastAppliedDecision: DarkPageDecision?
    private var injectedCommit: Int?

    init() {}

    nonisolated deinit {
        guard Thread.isMainThread else { return } // main-proof: returns off the main thread
        MainActor.assumeIsolated {
            applyTask?.cancel()
        }
    }

    /// Follows `tab` (the chrome's active page). Clears any prior store and cancels prior tasks.
    func follow(_ tab: any BrowserTab) {
        self.tab = tab
        store = tab.darkPagesStore
        applyTask?.cancel()
        applyTask = nil
        lastCommits = nil
        lastPhase = nil
        lastAppliedHost = nil
        lastAppliedDecision = nil
        injectedCommit = nil
        loop?.cancel()
        loop = ObservationLoop { [weak self, weak tab] in
            guard let self, let tab else { return }
            let state = tab.state
            let agentDriven = tab.isAgentDriven || (self.store?.isAgentTab(tab.id) ?? false)
            self.tabStateDidChange(
                url: state.url,
                phase: state.phase,
                commits: state.commits,
                isAgentDriven: agentDriven
            )
        }
    }

    /// Waits for any pending observation turn and in-flight script application (tests).
    func waitForPendingApply() async {
        // Let ObservationLoop's async MainActor re-arm turn run before checking `applyTask`.
        await Task.yield()
        await Task.yield()
        while let task = applyTask {
            await task.value
            if applyTask == task { break }
        }
    }

    private func tabStateDidChange(url: URL?, phase: BrowserLoadPhase, commits: Int, isAgentDriven: Bool) {
        let commitsChanged = lastCommits != commits
        let finishedNow = lastPhase != .finished && phase == .finished
        let firstObservation = lastPhase == nil
        lastCommits = commits
        lastPhase = phase

        // Never darken or disable on the previous document while a provisional navigation is in flight.
        if phase == .provisional { return }

        guard let tab, let store else { return }
        guard let url, let host = DarkPagesPolicy.eligibleHost(for: url) else {
            lastAppliedHost = nil
            lastAppliedDecision = nil
            return
        }
        if commitsChanged { injectedCommit = nil }

        let choice = store.choice(host: host, profile: tab.profileID)
        let decision = DarkPagesPolicy.decide(
            autoWhenDark: false,
            windowIsDark: isDarkAppearance(tab),
            url: url,
            isAgentDriven: isAgentDriven,
            siteChoice: choice,
            knownDarkSites: store.knownDarkSites
        )

        let tabDarkened = store.isTabDarkened(tab.id)
        if decision == .off {
            // If this tab was darkened earlier (e.g. a background tab or bfcache restore after the
            // user turned Dark Page off on another tab), always run disable() once.
            if tabDarkened || lastAppliedDecision == .on || lastAppliedDecision == .auto {
                apply(decision: .off, host: host, commit: commits, on: tab, store: store)
            } else {
                lastAppliedHost = host
                lastAppliedDecision = .off
            }
            return
        }

        // Apply on initial bind, every new committed document (including reloads), when load
        // finishes, or when the decision changed.
        guard firstObservation || commitsChanged || finishedNow || host != lastAppliedHost || decision != lastAppliedDecision else {
            return
        }
        apply(decision: decision, host: host, commit: commits, on: tab, store: store)
    }

    private func apply(decision: DarkPageDecision, host: String, commit: Int, on tab: any BrowserTab, store: DarkPagesStore) {
        lastAppliedHost = host
        lastAppliedDecision = decision
        let profile = tab.profileID
        let tabID = tab.id
        let tryFastPath = (decision == .on || decision == .auto) && injectedCommit == commit
        applyTask?.cancel()
        // task-owner: this follower's latest apply; switching tabs, navigating, or deinit cancels prior runs.
        applyTask = Task { [weak self, weak tab, weak store] in
            do {
                var raw: String?
                if tryFastPath {
                    guard let tab else { return }
                    let fast = DarkPagesScript.fastApplyScript(decision: decision)
                    let value = try await tab.evaluate(fast, world: .isolated, gesture: .cmux)
                    if case .string(let text) = value, text != "missing" {
                        raw = text
                    }
                }
                if raw == nil {
                    let script = await DarkPagesScript.applyScript(decision: decision)
                    guard !Task.isCancelled, let tab else { return }
                    guard let currentURL = tab.state.url,
                          tab.state.phase != .provisional,
                          DarkPagesPolicy.eligibleHost(for: currentURL) == host else { return }
                    let value = try await tab.evaluate(script, world: .isolated, gesture: .cmux)
                    if case .string(let text) = value { raw = text }
                }
                guard !Task.isCancelled, let store else { return }
                let rawStatus = DarkPagesScript.parseStatus(raw)
                let preserveOwn = decision == .off && rawStatus == .off
                    && (store.isKnownDarkSite(host) || store.status(host: host, profile: profile) == .own)
                let status: DarkPageStatus = preserveOwn ? .own : rawStatus
                store.setTabDarkened(status == .on, tabID: tabID)
                store.recordStatus(status, host: host, profile: profile)
                if status == .on {
                    self?.injectedCommit = commit
                } else if decision == .on, status == .own {
                    // Page declares `<meta name="darkreader-lock">`: clear `.on` so Page Info stays
                    // consistent ("Site's own dark theme" with toggle off) without re-disabling.
                    self?.lastAppliedDecision = .own
                    store.set(nil, host: host, profile: profile)
                }
            } catch {
                // Transient / closed / hibernated evaluate errors must never poison the shared host status.
                return
            }
        }
    }

    private func observeStore() {
        guard let observed = store else { return }
        observed.observe { [weak self] profile, host in
            guard let self, self.store === observed else { return false }
            guard let tab = self.tab, tab.profileID == profile, tab.state.phase != .provisional,
                  let url = tab.state.url, DarkPagesPolicy.eligibleHost(for: url) == host else {
                return true
            }
            let choice = observed.choice(host: host, profile: profile)
            let isAgent = tab.isAgentDriven || observed.isAgentTab(tab.id)
            let decision = DarkPagesPolicy.decide(
                autoWhenDark: false,
                windowIsDark: self.isDarkAppearance(tab),
                url: url,
                isAgentDriven: isAgent,
                siteChoice: choice,
                knownDarkSites: observed.knownDarkSites
            )
            if decision == .off,
               !observed.isTabDarkened(tab.id),
               self.lastAppliedDecision != .on,
               self.lastAppliedDecision != .auto {
                return true
            }
            self.apply(decision: decision, host: host, commit: tab.state.commits, on: tab, store: observed)
            return true
        }
        observed.observeAgentTabs { [weak self] tabID in
            guard let self, self.store === observed else { return false }
            guard let tab = self.tab, tab.id == tabID, tab.state.phase != .provisional,
                  let url = tab.state.url, let host = DarkPagesPolicy.eligibleHost(for: url) else {
                return true
            }
            if observed.isTabDarkened(tabID) || self.lastAppliedDecision == .on || self.lastAppliedDecision == .auto {
                self.apply(decision: .off, host: host, commit: tab.state.commits, on: tab, store: observed)
            }
            return true
        }
    }

    private func isDarkAppearance(_ tab: any BrowserTab) -> Bool {
        tab.contentView.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }
}
