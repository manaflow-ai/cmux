import CmuxNextWakeups
import Foundation

/// What a tab's loads write while it lives, whether or not its pane shows it (Chrome's HistoryTabHelper is per tab,
/// not per toolbar): each finished visit and title into history, each finished page once to `onPageFinished`, and a
/// typed https upgrade that failed falls back to http. With one chrome per pane (#32909 step B) a toolbar only sees
/// the tab it shows, so this follows the tab itself (`BrowserChromeTabState.loads`); a chrome that shows one page
/// only has its own.
@MainActor
final class BrowserPageLoads {
    var history: (any BrowserHistoryStore)?
    var onPageFinished: ((URL) -> Void)?
    /// Each committed main-frame URL once, as soon as its document replaces the old one (before it
    /// finishes loading): the host's `browser.siteEngines` check for a page that navigated.
    var onPageCommitted: ((URL) -> Void)?
    /// A new document replaced, at another URL, a page this tab had committed since it was followed, after the tab's
    /// first load ended (never a restored or woken page's own first load, its redirects included), as soon as it
    /// commits. A URL change with no new document (pushState, a fragment, an address echo) replaces nothing.
    var onPageReplaced: (() -> Void)?
    /// A typed https upgrade in flight (Chrome's http fallback).
    var httpsFallback = HTTPSUpgradeFallback()
    private var recordedURL: URL?
    private var recordedTitle: String?
    private var finishedURL: URL?
    private var committedURL: URL?
    /// The URL of the document committed last since the tab was followed, and the navigation that committed it
    /// (`onPageReplaced`).
    private var pageURL: URL?
    private var pageNavigation: BrowserNavigationID?
    private weak var tab: (any BrowserTab)?
    private var observation: ObservationLoop?

    /// Follows `tab`'s loads from now on (a tab's state follows its page from the start).
    func follow(_ tab: any BrowserTab) {
        guard tab !== self.tab else { return }
        observation?.cancel()
        self.tab = tab
        observation = ObservationLoop { [weak self] in self?.observe() }
    }

    /// The tab closed: nothing more is recorded.
    func stop() {
        observation?.cancel()
        observation = nil
        tab = nil
    }

    /// The tab was restored showing `url` (relaunch, hibernation wake): its first load of that page is not a new visit.
    func markRestored(_ url: URL?) {
        guard let url, recordedURL == nil else { return }
        recordedURL = url
    }

    private func observe() {
        guard let tab else { return }
        let state = tab.state
        if let http = httpsFallback.observe(state) {
            // task-owner: one load, after this observation (never a load inside the observed read).
            Task { @MainActor [weak tab] in tab?.load(http) }
        }
        if state.phase == .committed || state.phase == .finished, let url = state.url {
            if let onPageCommitted, url != committedURL {
                committedURL = url
                onPageCommitted(url)
            }
            notePage(state, url: url)
        }
        guard case .finished = state.phase, let url = state.url else { return }
        if let history {
            if url != recordedURL {
                recordedURL = url
                recordedTitle = state.title
                history.recordVisit(url: url, title: state.title, at: Date(),
                                   actor: tab.isAgentDriven ? "agent" : nil, sessionID: tab.isAgentDriven ? tab.agentSessionID : nil)
            } else if let title = state.title, title != recordedTitle, !tab.isAgentDriven {
                // The store retitles the person's newest visit of a URL; an agent tab's title is not theirs.
                recordedTitle = title
                history.updateTitle(title, for: url)
            }
        }
        if let onPageFinished, url != finishedURL {
            finishedURL = url
            onPageFinished(url)
        }
    }

    /// A new document is a navigation's commit, seen once (`.committed` with a navigation not counted yet); a URL change
    /// with no commit (pushState, a fragment, an address echo) keeps the document. Until the tab's first load ended
    /// (`hasEndedLoad`) every document only moves the baseline: a restored or woken page's own load, and a client
    /// redirect in it, replace nothing it had. A document seen only finished (its commit and end in one turn) is the
    /// baseline when there is none.
    private func notePage(_ state: BrowserTabState, url: URL) {
        if state.phase == .committed, let id = state.activeNavigation, id != pageNavigation {
            pageNavigation = id
            if state.hasEndedLoad, let before = pageURL, before != url, onPageReplaced != nil {
                // The main queue's next turn, after this observation: its work reads no state into the observed read.
                MainDelivery().later { [weak self] in self?.onPageReplaced?() }
            }
            pageURL = url
        } else if pageURL == nil {
            pageURL = url
        }
    }
}
