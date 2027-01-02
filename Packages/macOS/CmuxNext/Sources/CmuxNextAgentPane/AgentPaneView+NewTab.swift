import Foundation
import CmuxNextCompat

extension AgentPaneView {
    /// Cmd-T adopted this prewarmed page (plans/cmux-next/new-tab.md section
    /// 2.2): the model takes the tab's context, the page gets it as an
    /// `acpmux-newtab-adopt` event (WebKit runs it before any key typed after
    /// Cmd-T) and remounts the screen unless it already draws that context
    /// (``prepareNewTab(_:)``), and the theme follows the scope the view moved into. A page whose handshake the host did not
    /// answer yet can be a page that does not listen yet: such a page loses the event. With no page host, the reply to its
    /// `ready` calls this again (``AgentPaneBridge/reply(to:)``). With a page host no reply does: by a read of the page's
    /// source, a page there gets no context with its document, and it asks `newTab.context` only after it listens.
    public func adoptNewTab(_ page: AgentPaneNewTab) {
        adoptNewTab(page, replay: false)
    }

    func adoptNewTab(_ page: AgentPaneNewTab, replay: Bool) {
        if !replay {
            model.handshakeCwd = nil
            model.startFolders.answer = nil
        }
        // Read before the model takes the context: a painted page that drew another screen until now keeps that
        // screen's frame until it draws again.
        let previous = model.newTab
        let drewAnotherScreen = !replay && model.hasPainted && previous.map { !$0.drawsSameScreen(as: page) } == true
        let folderChanged = previous.map { !$0.hasSameFolder(as: page) } ?? true
        let keepsRememberedFrame = previous.map { $0.keepsCoverScreen(for: page) } == true
        model.adoptNewTab(page)
        model.newTabPrepared = false
        model.newTabAdoptUnheard = !model.hasHandshake
        show(page, sending: model.newTabForPage)
        if drewAnotherScreen {
            oweNewTabFrame(folderChanged: folderChanged, keepsRememberedFrame: keepsRememberedFrame)
        }
        // The New Tab data a chat page was not sent (``AgentPaneShownPushes/push(_:to:newTabOnly:_:)``).
        shownPushes.flush(self)
    }

    /// A parked spare takes `page`, the context a Cmd-T would give it, before the key (NewTabSparePool), unless it
    /// already draws that screen: its adoption then changes no screen. Only an untouched New Tab page that finished
    /// its handshake and first paint (an adopt event before React listens is lost); its handshake folder stays the
    /// load's (``AgentPaneModel/newTabPrepared``), its old remembered frame goes, and it is asked for the frame of
    /// its new screen where it waits (``oweNewTabFrame()``). Returns whether it took it.
    @discardableResult
    public func prepareNewTab(_ page: AgentPaneNewTab) -> Bool {
        var page = page
        page.postOnboardingAgents = nil
        guard model.hasHandshake, model.hasPainted, let previous = model.newTab, !model.userTouched,
              !previous.drawsSameScreen(as: page) else { return false }
        let folderChanged = !previous.hasSameFolder(as: page)
        let keepsRememberedFrame = previous.keepsCoverScreen(for: page)
        model.adoptNewTab(page)
        model.newTabPrepared = true
        show(page)
        oweNewTabFrame(folderChanged: folderChanged, keepsRememberedFrame: keepsRememberedFrame)
        return true
    }

    /// Promotes an already-visible blank New Tab to display the one-time post-onboarding
    /// inline agent setup rows right after onboarding finishes.
    public func showPostOnboardingAgentsIfPending() {
        guard UserDefaults.standard.bool(forKey: NewTabChoiceMemory.postOnboardingAgentsKey),
              window?.isVisible == true,
              !isHiddenOrHasHiddenAncestor,
              model.sessionId == nil,
              var page = model.newTab,
              page.parked != true,
              page.history != true,
              page.startsRemote != true,
              page.postOnboardingAgents != true else { return }
        UserDefaults.standard.set(false, forKey: NewTabChoiceMemory.postOnboardingAgentsKey)
        page.postOnboardingAgents = true
        adoptNewTab(page)
    }

    /// Outcome of preparing a parked or reserved New Tab view (``AgentPaneNewTabPreparer``).
    public enum PrepareNewTabResult {
        case ready(prepared: Bool)
        case deferred
    }

    /// A chat without a session that is a new tab page after all
    /// (``AgentPaneModel/becomeNewTab(_:)``): the page shows it at once.
    public func becomeNewTab(_ page: AgentPaneNewTab) {
        model.becomeNewTab(page)
        show(page, sending: model.newTabForPage)
        // The New Tab data a chat page was not sent (``AgentPaneShownPushes/push(_:to:newTabOnly:_:)``).
        shownPushes.flush(self)
    }

    /// The open tabs and workspaces changed while this page shows (Leo 2026-10-11: rows for New
    /// Tab pages and workspaces gone since stayed listed). The page's bar takes the new places in
    /// place, as an `acpmux-newtab-places` event, with no remount: what is typed stays.
    public func refreshNewTabPlaces(tabs: [AgentPaneOmnibar.Tab], workspaces: [AgentPaneOmnibar.Workspace]) {
        guard model.sessionId == nil, var page = model.newTab,
              page.omnibar.tabs != tabs || page.omnibar.workspaces != workspaces else { return }
        page.omnibar.tabs = tabs
        page.omnibar.workspaces = workspaces
        model.adoptNewTab(page)
        // Only the two lists that changed: the page takes `tabs` and `workspaces` from this event and keeps the
        // rest of its bar (webviews newtab/adoption.ts `useNewTabPlaces`). The whole bar (every palette action,
        // recent pages, commands) was 32 of the 37 ms after Ctrl-`'s handler: each tab change runs this before
        // the key's commit (NewTabPlacesFeed, SHORTCUT LATENCY 2026-11-02).
        guard let data = try? JSONCoders.encode(PlacesEvent(tabs: tabs, workspaces: workspaces)),
              let json = String(data: data, encoding: .utf8) else { return }
        evaluateScript("window.dispatchEvent(new CustomEvent('acpmux-newtab-places', {detail: \(json)}))")
    }

    /// The `acpmux-newtab-places` event's detail: the bar's open tabs and workspaces only.
    private nonisolated struct PlacesEvent: Encodable {
        let tabs: [AgentPaneOmnibar.Tab]
        let workspaces: [AgentPaneOmnibar.Workspace]
    }

    /// The Commands palette's actions for the bar arrived (``AgentPaneNewTabActions`` lists them after the page
    /// shows, so Cmd-T does not wait for them): the page takes them in place, in the same
    /// `acpmux-newtab-places` event, with no remount, so what is typed stays. The actions' JSON comes encoded
    /// (off the main thread, once for every page); only the page's own tabs and workspaces are encoded here.
    public func refreshNewTabActions(_ listed: AgentPaneNewTabListedActions) {
        guard model.sessionId == nil, var page = model.newTab, page.omnibar.actions != listed.actions else { return }
        page.omnibar.actions = listed.actions
        model.adoptNewTab(page)
        guard let tabs = try? JSONCoders.encode(page.omnibar.tabs), let workspaces = try? JSONCoders.encode(page.omnibar.workspaces),
              let tabsJSON = String(data: tabs, encoding: .utf8), let workspacesJSON = String(data: workspaces, encoding: .utf8) else { return }
        // The page's places handler sets the bar's tabs and workspaces from each event: they go with the actions.
        let detail = "{\"tabs\":\(tabsJSON),\"workspaces\":\(workspacesJSON),\"actions\":\(listed.json)}"
        evaluateScript("window.dispatchEvent(new CustomEvent('acpmux-newtab-places', {detail: \(detail)}))")
    }

    private func show(_ page: AgentPaneNewTab, sending sent: AgentPaneNewTab? = nil) {
        // The page's own part, joined in the page with the shared text that its document has (``AgentPaneNewTabShared``).
        guard model.newTab == page, let json = model.newTabScriptValue(sent ?? page) else { return }
        evaluateScript("window.dispatchEvent(new CustomEvent('acpmux-newtab-adopt', {detail: \(json)}))")
        applyTheme()
    }
}

/// Tracks parked and reserved New Tab views waiting for first paint and handshake before `prepareNewTab(_:)` runs.
public struct AgentPaneNewTabPreparer {
    private var awaitingPaint: Set<ObjectIdentifier> = []
    private var awaitingHandshake: Set<ObjectIdentifier> = []
    private var folderTracking: CancellableTracking.Held?

    public init() {}

    /// Prepares `view` once handshaked and painted; while still loading, registers at most one
    /// callback per missing readiness signal (`whenPainted` / `whenHandshaked`) and returns `.deferred`.
    public mutating func prepare(_ view: AgentPaneView, page: AgentPaneNewTab,
                                 whenReady: (@MainActor () -> Void)? = nil) -> AgentPaneView.PrepareNewTabResult {
        let id = ObjectIdentifier(view)
        guard view.model.hasHandshake, view.model.hasPainted else {
            if let whenReady {
                if !view.model.hasPainted, awaitingPaint.insert(id).inserted {
                    view.model.whenPainted { whenReady() }
                }
                if !view.model.hasHandshake, awaitingHandshake.insert(id).inserted {
                    view.model.whenHandshaked { whenReady() }
                }
            }
            return .deferred
        }
        awaitingPaint.remove(id)
        awaitingHandshake.remove(id)
        return .ready(prepared: view.prepareNewTab(page))
    }

    /// The folder `read` gives for the page to prepare. `changed` runs once when a value it read changes (a `cd` in the
    /// focused terminal, a chat's folder pick), which moves no focus and no layout; the next read arms it again.
    @MainActor public mutating func folder(_ read: () -> String?, changed: @escaping @MainActor @Sendable () -> Void) -> String? {
        let (folder, registration) = CancellableTracking.track(read) {
            MainDelivery().run { changed() }
        }
        folderTracking = registration.held
        return folder
    }

    public mutating func reset() {
        awaitingPaint.removeAll()
        awaitingHandshake.removeAll()
    }
}
