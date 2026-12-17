public import CmuxNextSettings
import Foundation

/// `browser.page.right` (`cmux browser right <verb>`): the browser in the
/// column right of the caller's chat. For a Chief (the Home chat, or a run that
/// names no caller) that is the column right of the Home chat, the one every
/// Chief shows and drives pages in, local or cloud
/// (plans/cmux-next/chief-browser-use-DESIGN.md). For any other agent (a chat
/// or terminal the request's `caller` names) it is the column right of its own
/// chat in its own workspace: an agent's browser work stays in its workspace,
/// never in Home beside the Chief or in a workspace the person looks at
/// (https://github.com/manaflow-ai/cmux/issues/74419). A caller the topology no
/// longer shows is refused, never placed in Home.
///
/// Params: `agent` (the name its cursor shows; the lease holder), `verb` (the
/// `browser.page.*` method the CLI runs next; absent counts as a write),
/// `url` (the caller navigates: an agent without its own tab there gets a new
/// one with this URL instead of taking the person's tab), `take: true` (the
/// person handed their shown tab over), `release: true` (drop the agent's
/// leases). The answer names the tab the CLI then runs its verb on: `tab`,
/// `pane`, `workspace`, `created`, `navigated` (the new tab already loads
/// `url`), `shared` (the person's tab, for reading only).
///
/// Order: the agent's own tab in that column, else (no URL) a tab there it
/// already drives, else the browser tab the column shows, which a read verb
/// gets without a lease and any other verb only with `take` (else
/// `user_tab`: agents never drive the person's page unasked), else (only with
/// a URL: a verb with none answers `no_tab`, never a blank tab) a new tab
/// opened in that column through the `openBrowser` action, never in the
/// chat's dock, never with focus, and unselected while the person's focus is
/// in that pane (plans/cmux-next/agent-browser-passkey-DESIGN.md 3.1). A tab
/// another agent holds answers `lease_held` naming the holder. With no
/// column right of the chat the new tab opens in a new column (a split) right
/// of the chat, in the chat's own workspace (``openPlace(column:topology:own:)``),
/// and the agent's own tab is then found anywhere in that workspace. It never
/// opens beside the person's focused tab in another workspace (#74419).
extension BrowserPageService {
    /// `openBrowser`'s profile value for the clean agent profile: no extensions, no cookies shared
    /// with the person's profiles (plans/cmux-next/passwords.md, section 3.4).
    static let agentBrowserProfileName = "agent"

    /// The agent profile's fixed id, which `openBrowser` creates on first use.
    public static let agentBrowserProfileID = "a9e70000-0000-4000-8000-00000000c0de"

    /// True for a tab of the agent profile, or a tab whose profile the topology does not report.
    static func isAgentProfile(_ id: String?) -> Bool {
        guard let id else { return true }
        return id.lowercased() == agentBrowserProfileID
    }

    /// How long an open waits for the new tab (as `browser.open_split`).
    static let rightOpenLimit: Duration = .seconds(20)

    /// The verbs that only read a page: they may run on the person's shown tab.
    static let rightReadVerbs: Set<String> = [
        "browser.page.snapshot", "browser.page.screenshot", "browser.page.state", "browser.page.wait", "browser.page.tabs",
        "browser.page.text", "browser.page.value", "browser.page.passkey_status",
        // Not a read, but it only asks the person: their click runs it.
        "browser.page.passkey",
    ]

    func rightMethod(router: ControlRouter) -> ControlMethod {
        let leases = leases
        return .async("browser.page.right") { [weak router] call in
            guard let router else { throw ControlRouter.stopped }
            let agent = Self.optionalString(call, "agent") ?? "agent"
            if call.request.params["release"]?.boolValue == true {
                // An agent releases only in its own workspace: another agent of the same name keeps its
                // tabs elsewhere (#74419). A Chief (no agent caller) releases everywhere, as before.
                // One the app no longer places releases nothing: its leases lapse on their own.
                var scope: Set<String>?
                if let caller = try ControlCaller(call.request.params), caller.hasLocation, !caller.homeChat {
                    scope = ControlCallerLocation.resolve(caller, in: call.snapshot.topology)
                        .map { Set(BrowserRightColumn.resolve(near: $0).workspaceBrowserTabs.map(\.id)) } ?? []
                }
                let released = await leases.release(agent, within: scope)
                // The tab the agent opened is its own: release closes it, so agents' tabs do not pile up
                // (222 live agent tabs in one app). A tab of the person's it held is only handed back.
                let closed = try await Self.closeOwnTab(released.opened, call: call, router: router)
                return ["agent": .string(agent), "released": .array(released.held.map(JSONValue.string)),
                        "closed": .array(closed.map(JSONValue.string))]
            }
            let url = Self.optionalString(call, "url")
            let reads = Self.optionalString(call, "verb").map(Self.rightReadVerbs.contains) ?? false
            let take = call.request.params["take"]?.boolValue == true
            let topology = call.snapshot.topology
            let column = try Self.rightColumn(call.request.params, in: topology)
            func answer(_ tab: String, created: Bool, navigated: Bool, shared: Bool = false) -> JSONValue {
                let now = router.snapshots.current.topology
                let place = Self.place(of: tab, in: now) ?? Self.place(of: tab, in: topology)
                return ["tab": .string(tab), "pane": .optional(place?.pane ?? column.pane?.id),
                        "workspace": .string(place?.workspace ?? column.workspace.publicID),
                        "agent": .string(agent), "created": .bool(created), "navigated": .bool(navigated), "shared": .bool(shared)]
            }
            func held(_ holder: String, _ tab: String) -> ControlError { Self.leaseHeld(holder: holder, tab: tab) }
            // An agent's own and held tabs anywhere in its own workspace (a column can hold more than one
            // pane); a Chief's in the column right of the Home chat, else anywhere in Home. Never a tab in
            // another workspace (#74419).
            let candidates = column.caller != nil || column.pane == nil ? column.workspaceBrowserTabs : column.browserTabs
            // Its own tabs in the agent profile only: one from before in the person's profile
            // (their extensions) would refuse every page call, so a new one opens instead.
            let usable = Set(candidates.filter { Self.isAgentProfile($0.browserProfileID) }.map(\.id))
            if let own = await leases.openedTab(of: agent, among: usable) {
                if let holder = await leases.acquire(own, for: agent) { throw held(holder, own) }
                return answer(own, created: false, navigated: false)
            }
            let standing = BrowserAgentSignedOut(call)
            // A tab it already drives stays its own, even once another tab is shown (only Agents-profile tabs
            // while `browser.agents.openSignedOut` is on).
            let heldPool = standing != nil ? Array(usable) : candidates.map(\.id)
            if url == nil, let kept = await leases.heldTab(of: agent, among: heldPool) {
                _ = await leases.acquire(kept, for: agent)
                return answer(kept, created: false, navigated: false)
            }
            if url == nil, column.pane != nil, let shown = column.shownBrowserTab {
                if let standing, !Self.isAgentProfile(shown.browserProfileID) {
                    let verb = Self.optionalString(call, "verb")
                    if take || verb.map({ !BrowserAgentSignedOut.tabOnlyPageMethods.contains($0) }) ?? true {
                        try standing.check(profile: shown.browserProfileID, tab: shown.id)
                    }
                }
                if take {
                    if let holder = await leases.acquire(shown.id, for: agent) { throw held(holder, shown.id) }
                    return answer(shown.id, created: false, navigated: false)
                }
                if reads { return answer(shown.id, created: false, navigated: false, shared: true) }
                throw ControlError(code: "user_tab",
                                   message: ControlStrings.text("control.error.rightUserTab",
                                                                "The shown tab is the person's: read it, or open your own with `cmux browser right navigate <url>`"),
                                   data: ["tab": .string(shown.id), "url": .string(shown.url ?? "about:blank")])
            }
            // No URL and no tab to run the verb on: a new tab would be a blank New Tab page nobody asked
            // for, left at the strip's end (Leo 2026-12-10: "randomly, a white new tab in our built in
            // browwser sometimes opens"). The agent opens its own with a URL instead.
            guard let url else {
                throw ControlError(code: "no_tab", message: ControlStrings.text("control.error.rightNoTab",
                    "No tab of yours to run this on: open one with `cmux browser right navigate <url>`"))
            }
            let own = await leases.ownTab(of: agent, among: candidates.map(\.id))
            let opened = try await Self.openRightTab(Self.openPlace(column: column, topology: topology, own: own), url: url, call: call, router: router)
            if let holder = await leases.acquire(opened, for: agent, opened: true) { throw held(holder, opened) }
            return answer(opened, created: true, navigated: url != nil)
        }.claimingProgress().withLimit { _, _ in Self.rightOpenLimit }
    }

    /// The column `browser.page.right` works in for the request's caller: an agent's (a chat or terminal
    /// `caller` names, not the Home chat) is the column right of its own chat, in its own workspace; a
    /// Chief's (the Home chat, or no caller) is the column right of the Home chat. An agent the topology
    /// does not show is refused, never given Home's column (#74419).
    static func rightColumn(_ params: [String: JSONValue], in topology: ControlTopology) throws -> BrowserRightColumn {
        if let caller = try ControlCaller(params), caller.hasLocation, !caller.homeChat {
            guard let location = ControlCallerLocation.resolve(caller, in: topology) else { throw BrowserCallerTarget.missingCaller(caller) }
            return BrowserRightColumn.resolve(near: location)
        }
        guard let column = BrowserRightColumn.resolve(in: topology) else {
            throw ControlError(code: "not_found", message: ControlStrings.text("control.error.rightNoHome", "No Home workspace"))
        }
        return column
    }

    /// Where a new agent tab opens. Leo 2026-11-23: "you should be able to simply open it to the left
    /// or right of your current tab or pane or split depending".
    enum OpenPlace: Equatable {
        /// Beside `anchor` in `pane` (the column right of the caller's chat); unselected when `background`
        /// (the person works in that pane).
        case beside(anchor: String, pane: String, background: Bool)
        /// A new column right of the Home chat (a Chief's, with no column there).
        case besideHomeChat
        /// A new column right of the agent's own chat `chat`, in its own workspace (an agent's, with no
        /// column there): `openBrowser` run as that agent (`beside_caller`, ControlCaller). A terminal
        /// caller, which `beside_caller` does not place, gets the tab beside its terminal instead.
        case besideCaller(ControlCaller, chat: String)
    }

    /// The column right of the caller's chat when there is one; else a new column right of that chat, in
    /// its own workspace. Never beside the person's focused tab in another workspace: an agent's browser
    /// stays in its own workspace (#74419). `own`: the agent's own tab (opened or held); in the column, the
    /// new tab opens right after it, not at the strip's end (Leo 2026-11-30: "immediately to the right of
    /// your own tab").
    static func openPlace(column: BrowserRightColumn, topology: ControlTopology, own: String? = nil) -> OpenPlace {
        let focus = topology.focus
        if let pane = column.pane, let own, pane.tabs.contains(where: { $0.id == own }) {
            return .beside(anchor: own, pane: pane.id, background: focus.paneID == pane.id)
        }
        // An agent's column with no browser (a terminal pane): `beside_caller` places the tab as every other
        // agent browser is placed, a split below a lone pane of another kind, never a tab in that terminal.
        if let pane = column.pane, column.caller == nil || ControlCallerLocation.kinds(of: pane).contains("browser"),
           let anchor = pane.selectedTabID ?? pane.tabs.first?.id {
            return .beside(anchor: anchor, pane: pane.id, background: focus.paneID == pane.id)
        }
        guard let location = column.caller else { return .besideHomeChat }
        return .besideCaller(location.caller, chat: location.tab.id)
    }

    /// Every app browser tab, any workspace.
    static func allBrowserTabs(in topology: ControlTopology) -> [ControlTabInfo] {
        topology.workspaces.flatMap(\.screens).flatMap(\.panes).flatMap(\.tabs).filter { $0.kind == "browser" && $0.page == nil }
    }

    /// The pane and public workspace id holding `tab`.
    static func place(of tab: String, in topology: ControlTopology) -> (pane: String, workspace: String)? {
        for workspace in topology.workspaces {
            for screen in workspace.screens {
                if let pane = screen.panes.first(where: { $0.tabs.contains { $0.id == tab } }) { return (pane.id, workspace.publicID) }
            }
        }
        return nil
    }

    /// Closes each of `tabs` through `closeTab` (the path `cmux browser right close` runs) when it is still an
    /// app browser tab of the agent profile; returns the tabs closed. Never a tab of the person's profile.
    static func closeOwnTab(_ tabs: [String], call: ControlCall, router: ControlRouter) async throws -> [String] {
        var closed: [String] = []
        for tab in tabs { closed += try await closeOneOwnTab(tab, call: call, router: router) }
        return closed
    }

    private static func closeOneOwnTab(_ tab: String, call: ControlCall, router: ControlRouter) async throws -> [String] {
        guard let info = allBrowserTabs(in: router.snapshots.current.topology).first(where: { $0.id == tab }),
              isAgentProfile(info.browserProfileID) else { return [] }
        var params: [String: JSONValue] = ["action": "closeTab", "wait": true, "target": .string("tab:" + tab)]
        if let origin = call.request.params["origin"] { params["origin"] = origin }
        if let key = call.request.params["idempotency_key"]?.stringValue { params["idempotency_key"] = .string(key + ".close." + tab) }
        let request = ControlRequest(id: call.request.id, method: call.method, params: params)
        _ = try await router.runAction(ControlCall(request: request, snapshot: router.snapshots.current, connection: call.connection,
                                                   deadline: call.deadline, progress: call.progress, engineStartMark: call.engineStartMark))
        return [tab]
    }

    /// Opens a browser tab at `place` through `openBrowser` (never with focus) and returns its id.
    private static func openRightTab(_ place: OpenPlace, url: String?, call: ControlCall, router: ControlRouter) async throws -> String {
        var params: [String: JSONValue] = ["action": "openBrowser", "wait": true, "focus": false]
        switch place {
        case let .beside(anchor, _, background):
            params["target"] = .string("tab:" + anchor)
            params["background"] = .bool(background)
        case .besideHomeChat:
            // The Home chat as the caller: the app opens a new column right of it, never in its dock.
            params["caller"] = ["home_chat": true]
        case let .besideCaller(caller, chat):
            if let session = caller.agentSession {
                // The agent as the caller: `beside_caller` opens a new column right of its own chat, in
                // its own workspace, never in Home or the focused workspace.
                var wire: [String: JSONValue] = ["agent_session": .string(session)]
                if let key = caller.workspaceKey { wire["workspace"] = .string(key) }
                params["caller"] = .object(wire)
            } else {
                // A terminal, which `beside_caller` does not place: aimed at its own tab with the terminal as
                // the caller, so the app opens it where a Cmd-click from that terminal would (the pane on its
                // right, else a new pane beside it), in its own workspace, unselected.
                params["target"] = .string("tab:" + chat)
                params["background"] = .bool(true)
                if let terminal = caller.terminalID { params["caller"] = ["terminal_id": .string(terminal)] }
            }
        }
        // The agent's own tab: the extension-free agent profile (cmux makes it on first use), so
        // the extension rule never refuses it and the person's profiles and extensions stay theirs.
        var args: [String: JSONValue] = ["profile": .string(agentBrowserProfileName)]
        if let url { args["url"] = .string(url) }
        params["args"] = .object(args)
        if let origin = call.request.params["origin"] { params["origin"] = origin }
        if let key = call.request.params["idempotency_key"] { params["idempotency_key"] = key }
        let before = Set(allBrowserTabs(in: call.snapshot.topology).map(\.id))
        let request = ControlRequest(id: call.request.id, method: call.method, params: params)
        let run = try await router.runAction(ControlCall(request: request, snapshot: call.snapshot, connection: call.connection,
                                                         deadline: call.deadline, progress: call.progress, engineStartMark: call.engineStartMark))
        let browsers = Set(allBrowserTabs(in: router.snapshots.current.topology).map(\.id))
        let created = run["created"]?.arrayValue?.compactMap(\.stringValue) ?? []
        if let tab = created.first(where: { browsers.contains($0) }) ?? browsers.subtracting(before).sorted().first {
            return tab
        }
        throw ControlError(code: "operation_failed",
                           message: ControlStrings.format("control.error.createdNoSurface", "%@: the action ran but created no surface", call.method))
    }
}
