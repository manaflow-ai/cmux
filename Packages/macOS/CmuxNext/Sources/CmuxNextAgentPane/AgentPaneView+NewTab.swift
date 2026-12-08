import Foundation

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
            model.suppressesNewTabAutoFocus = false
        }
        model.adoptNewTab(page)
        model.newTabPrepared = false
        model.newTabAdoptUnheard = !model.hasHandshake
        show(page, sending: model.newTabForPage)
        // The New Tab data a chat page was not sent (``AgentPaneShownPushes/push(_:to:newTabOnly:_:)``).
        shownPushes.flush(self)
    }

    /// A parked spare takes `page`, the context a Cmd-T would give it, before the key (NewTabSparePool), unless it
    /// already draws that screen: its adoption then changes no screen. Only an untouched New Tab page that finished
    /// its handshake and first paint (an adopt event before React listens is lost); its handshake folder stays the
    /// load's (``AgentPaneModel/newTabPrepared``), and its old remembered frame goes. Returns whether it took it.
    @discardableResult
    public func prepareNewTab(_ page: AgentPaneNewTab) -> Bool {
        guard model.hasHandshake, model.hasPainted, model.newTab != nil, !model.userTouched,
              model.newTab?.drawsSameScreen(as: page) != true else { return false }
        model.adoptNewTab(page)
        model.newTabPrepared = true
        model.suppressesNewTabAutoFocus = false
        redraw.forgetRememberedFrame()
        show(page)
        return true
    }

    /// Outcome of preparing a parked or reserved New Tab view (``AgentPaneNewTabPreparer``).
    public enum PrepareNewTabResult {
        case ready(prepared: Bool)
        case deferred
    }

    /// A chat without a session that is a new tab page after all
    /// (``AgentPaneModel/becomeNewTab(_:)``): the page shows it at once.
    public func becomeNewTab(_ page: AgentPaneNewTab) {
        model.suppressesNewTabAutoFocus = false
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
        guard let data = try? JSONEncoder().encode(PlacesEvent(tabs: tabs, workspaces: workspaces)),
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
    public func refreshNewTabActions(_ listed: AgentPaneNewTabActions.Listed) {
        guard model.sessionId == nil, var page = model.newTab, page.omnibar.actions != listed.actions else { return }
        page.omnibar.actions = listed.actions
        model.adoptNewTab(page)
        let encoder = JSONEncoder()
        guard let tabs = try? encoder.encode(page.omnibar.tabs), let workspaces = try? encoder.encode(page.omnibar.workspaces),
              let tabsJSON = String(data: tabs, encoding: .utf8), let workspacesJSON = String(data: workspaces, encoding: .utf8) else { return }
        // The page's places handler sets the bar's tabs and workspaces from each event: they go with the actions.
        let detail = "{\"tabs\":\(tabsJSON),\"workspaces\":\(workspacesJSON),\"actions\":\(listed.json)}"
        evaluateScript("window.dispatchEvent(new CustomEvent('acpmux-newtab-places', {detail: \(detail)}))")
    }

    /// Suppresses pending `nt-boot.js` and lazy React composer auto-focus while native chrome
    /// (`NewTabOmnibarRow` on Cmd-L or click) owns the keyboard over this New Tab page.
    public func suppressNewTabAutoFocus() {
        guard model.sessionId == nil, model.newTab != nil else { return }
        model.suppressesNewTabAutoFocus = true
        evaluateScript(AgentPaneNewTabAutoFocus.suppressScript)
    }

    private func show(_ page: AgentPaneNewTab, sending sent: AgentPaneNewTab? = nil) {
        // The page's own part, joined in the page with the shared text that its document has (``AgentPaneNewTabShared``).
        guard model.newTab == page, let json = model.newTabScriptValue(sent ?? page) else { return }
        let prefix = model.suppressesNewTabAutoFocus
            ? AgentPaneNewTabAutoFocus.initialFlagScript(suppressed: true)
            : AgentPaneNewTabAutoFocus.allowScript
        evaluateScript("\(prefix)window.dispatchEvent(new CustomEvent('acpmux-newtab-adopt', {detail: \(json)}))")
        applyTheme()
    }
}

/// Tracks parked and reserved New Tab views waiting for first paint and handshake before `prepareNewTab(_:)` runs.
public struct AgentPaneNewTabPreparer {
    private var awaitingPaint: Set<ObjectIdentifier> = []
    private var awaitingHandshake: Set<ObjectIdentifier> = []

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

    public mutating func reset() {
        awaitingPaint.removeAll()
        awaitingHandshake.removeAll()
    }
}
