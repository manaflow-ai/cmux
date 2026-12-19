public import CmuxNextSettings
import Foundation

/// `browser.open_split` (`cmux open <url>`, `cmux open -`, cmux-chat):
/// opens one browser tab through the app's `openBrowser` action, the path
/// `cmux browser open` and `cmux tab create browser` take, so the tab is a
/// frontend browser tab and `created` names it (cx-i2iu).
///
/// Params:
/// - `url` (required): an absolute `http` or `https` URL. It is never put in
///   a reply, an error message or a log line, so a one-time code or token in
///   its query stays with the caller.
/// - `workspace_id`: the workspace whose pane gets the tab (`ws_…`, key or
///   handle). Its pane is the one a window shows focused, else its first
///   screen's default pane. When that pane holds an agent chat, the tab opens
///   in the column right of the chat, as the chat's own agent's would
///   (`placeBesideTargetChat`, ControlCaller), never in the chat's pane.
///   Naming a background workspace never switches the view unless `focus` is true.
/// - `terminal_id`: the caller's terminal (`CMUX_TUI_TERMINAL_ID`): its pane
///   gets the tab when no workspace is named. An unknown terminal (another
///   session's) falls through to the focused pane.
/// - `caller`: `{agent_session}` of the agent that asks (`CMUX_AGENT_SESSION`):
///   with no workspace named, the tab opens beside its chat (beside_caller,
///   ControlCaller), ahead of `terminal_id`.
/// - `focus` (default false): true lets the run change the view and then
///   shows the new tab (`tab.focus`), as `action.run focus: true` does.
/// - `browser.agents.openSignedOut` on: a URL an agent opens (``BrowserAgentSignedOut``) opens in the
///   Agents profile, signed in nowhere.
/// - `transparent_background`: cmux-next browser tabs are always opaque, so
///   `true` is refused (`unsupported`); `false` is accepted.
/// - `idempotency_key`, `origin`: as `action.run`; `after`: the router's read barrier.
///
/// Placement (state-ownership.md 3): the named workspace, else the caller's
/// terminal pane, else the focused pane of the front window, else (the window
/// shows a page such as Home, so it has no focused pane) the default pane of
/// the workspace under that page (never the Home workspace, which the window
/// draws as the Home page: then its first other workspace), and then the
/// window shows the tab, or the person would see nothing. The CLI's `browser
/// open` uses the daemon's current pane for that last case; the app uses its
/// own window's workspaces.
///
/// The name is cmux's v1 method (the CLI's `open` verb sends it); cmux-next
/// always opens a tab in a pane, never a new split.
struct BrowserOpenSplitRun {
    /// The open waits for the tab's echo, then a reveal may wait for its own.
    static let limit: Duration = .seconds(20)

    /// The method `router` serves (a builtin, ControlRouter+Builtins).
    static func method(router: ControlRouter) -> ControlMethod {
        .async("browser.open_split") { [weak router] call in
            guard let router else { throw ControlRouter.stopped }
            return try await BrowserOpenSplitRun(router: router).run(call)
        }.claimingProgress().withLimit { _, _ in limit }
    }

    let router: ControlRouter

    func run(_ call: ControlCall) async throws -> JSONValue {
        let request = try BrowserOpenSplitRequest(call.params, method: call.method)
        let placement = try BrowserOpenSplitPlacement.resolve(request, in: call.snapshot.topology, method: call.method)
        var args: [String: JSONValue] = ["url": .string(request.url)]
        // An agent's tab (`cmux open <url>` from its shell) opens in the Agents profile while
        // `browser.agents.openSignedOut` is on: the forwarded run may no longer say who asked.
        if let agent = BrowserAgentSignedOut(call) { args = try agent.agentTabArguments(args) }
        var params: [String: JSONValue] = [
            "action": "openBrowser",
            "args": .object(args),
            "wait": true,
            "focus": .bool(request.focus),
        ]
        if let origin = request.origin { params["origin"] = .string(origin) }
        if let tab = placement.targetTab { params["target"] = .string("tab:" + tab) }
        // A named workspace names no pane: right of its agent chat when its pane holds one.
        if placement.kind == .workspace { params["beside_chat"] = true }
        // Keep the author even when a named workspace picked the destination.
        // The explicit target above wins over beside-caller placement.
        if placement.kind.isBesideCaller || placement.kind == .workspace, let session = request.agentSession {
            var caller: [String: JSONValue] = ["agent_session": .string(session)]
            if let key = request.callerWorkspace { caller["workspace"] = .string(key) }
            params["caller"] = .object(caller)
        }
        if let key = request.idempotencyKey { params["idempotency_key"] = .string(key) }
        let opened = try await router.runAction(forwarding(call, method: "action.run", params))
        let topology = router.snapshots.current.topology
        let created = opened["created"]?.arrayValue?.compactMap(\.stringValue) ?? []
        guard let tabID = created.first(where: { topology.tab(id: $0) != nil }) ?? created.first(where: { $0.hasPrefix("tab_") }) else {
            throw ControlError(code: "operation_failed",
                               message: ControlStrings.format("control.error.createdNoSurface", "%@: the action ran but created no surface", call.method))
        }
        var reply: [String: JSONValue] = [
            "tab_id": .string(tabID),
            "created": .array(created.map(JSONValue.string)),
            "placement": .string(placement.kind.rawValue),
            "replayed": opened["replayed"] ?? false,
            "sequence": opened["sequence"] ?? .null,
        ]
        if let located = topology.tab(id: tabID) {
            reply["pane_id"] = .string(located.pane.id)
            reply["workspace_id"] = .string(located.workspace.publicID)
        }
        guard request.focus || placement.kind == .windowWorkspace else {
            reply["revealed"] = false
            return .object(reply)
        }
        // Best effort: the tab exists either way, so a failed reveal is
        // reported in the reply, never as a failed open.
        var reveal: [String: JSONValue] = ["action": "tab.focus", "target": .string("tab:" + tabID), "focus": true, "wait": true]
        if let origin = request.origin { reveal["origin"] = .string(origin) }
        if let key = request.idempotencyKey { reveal["idempotency_key"] = .string(key + ".reveal") }
        do {
            // Against the snapshot that shows the new tab, or its target would not resolve.
            _ = try await router.runAction(forwarding(call, method: "action.run", reveal, snapshot: router.snapshots.current))
            reply["revealed"] = true
        } catch let error as ControlError {
            reply["revealed"] = false
            reply["reveal_error"] = ["code": .string(error.code), "message": .string(error.message)]
        }
        return .object(reply)
    }

    private func forwarding(_ call: ControlCall, method: String, _ params: [String: JSONValue],
                            snapshot: ControlSnapshot? = nil) -> ControlCall {
        ControlCall(request: ControlRequest(id: call.request.id, method: method, params: params), snapshot: snapshot ?? call.snapshot,
                    connection: call.connection, deadline: call.deadline, progress: call.progress, engineStartMark: call.engineStartMark)
    }
}

/// The checked params of one `browser.open_split`.
struct BrowserOpenSplitRequest: Sendable, Equatable {
    /// `after` is the router's read barrier (applied before the body runs);
    /// the CLI sends it with every request.
    static let parameters: Set<String> = ["url", "workspace_id", "terminal_id", "caller", "focus", "transparent_background",
                                          "idempotency_key", "origin", "after"]

    var url: String
    var workspaceID: String?
    var terminalID: String?
    /// `caller.agent_session`: the agent whose chat the tab opens beside.
    var agentSession: String?
    /// `caller.workspace`: the workspace the agent session runs in, for an agent whose chat no tab shows.
    var callerWorkspace: String?
    var focus: Bool
    var idempotencyKey: String?
    var origin: String?

    init(_ params: [String: JSONValue], method: String) throws {
        // A param this method does not know is refused, never ignored.
        if let unknown = params.keys.sorted().first(where: { !Self.parameters.contains($0) }) {
            throw ControlError.invalidParams(ControlStrings.format("control.error.unknownParam", "%1$@ does not take params.%2$@", method, unknown))
        }
        guard let raw = params["url"], !raw.isNull else {
            throw ControlError.invalidParams(ControlStrings.format("control.error.missingParam", "%1$@ requires params.%2$@", method, "url"))
        }
        guard let url = raw.stringValue else {
            throw ControlError.invalidParams(ControlStrings.format("control.error.mustBeString", "%@ must be a string", "url"))
        }
        guard Self.isWebURL(url) else {
            throw ControlError.invalidParams(ControlStrings.format("control.error.openSplitURLScheme", "%@ opens only absolute http and https URLs", method))
        }
        self.url = url
        workspaceID = try Self.string(params, "workspace_id")
        terminalID = try Self.string(params, "terminal_id")
        let caller = try ControlCaller(params)
        agentSession = caller?.agentSession
        callerWorkspace = caller?.workspaceKey
        focus = try Self.bool(params, "focus") ?? false
        if try Self.bool(params, "transparent_background") == true {
            throw ControlError(code: "unsupported",
                               message: ControlStrings.format("control.error.openSplitTransparent",
                                                              "%@ cannot open a transparent browser tab; omit transparent_background",
                                                              method),
                               data: ["param": "transparent_background"])
        }
        idempotencyKey = try ControlRouter.idempotencyKey(params)
        origin = try Self.string(params, "origin")
    }

    /// An absolute `http`/`https` URL with a host and no whitespace.
    static func isWebURL(_ text: String) -> Bool {
        guard !text.isEmpty, !text.contains(where: { $0.isWhitespace || $0.isNewline }),
              let components = URLComponents(string: text),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty else { return false }
        return true
    }

    private static func string(_ params: [String: JSONValue], _ name: String) throws -> String? {
        guard let value = params[name], !value.isNull else { return nil }
        guard let text = value.stringValue else {
            throw ControlError.invalidParams(ControlStrings.format("control.error.mustBeString", "%@ must be a string", name))
        }
        return text.isEmpty ? nil : text
    }

    private static func bool(_ params: [String: JSONValue], _ name: String) throws -> Bool? {
        guard let value = params[name], !value.isNull else { return nil }
        guard let flag = value.boolValue else {
            throw ControlError.invalidParams(ControlStrings.format("control.error.boolShape", "%@ must be true or false", name))
        }
        return flag
    }
}

/// Where a `browser.open_split` tab goes: a tab of the target pane
/// (`openBrowser` takes a tab target), or nil for the app's focused pane.
struct BrowserOpenSplitPlacement: Sendable, Equatable {
    enum Kind: String, Sendable {
        /// The workspace `workspace_id` names.
        case workspace
        /// The pane of the caller's terminal.
        case callerTerminal = "caller_terminal"
        /// The focused pane of the front window.
        case focusedPane = "focused_pane"
        /// The window shows a page: the default pane of its workspace, then revealed.
        case windowWorkspace = "window_workspace"
        /// The column right of the agent caller's chat.
        case besideCaller = "beside_caller"
        /// No column is right of the chat: a new one there.
        case besideCallerNewColumn = "beside_caller_new_column"

        var isBesideCaller: Bool { self == .besideCaller || self == .besideCallerNewColumn }
    }

    var kind: Kind
    var targetTab: String?

    static func resolve(_ request: BrowserOpenSplitRequest, in topology: ControlTopology, method: String) throws -> Self {
        try resolve(workspaceID: request.workspaceID, agentSession: request.agentSession, terminalID: request.terminalID,
                    callerWorkspace: request.callerWorkspace, in: topology, method: method)
    }

    /// The placement for a named workspace, an agent caller or the caller's terminal (`file.open` too).
    static func resolve(workspaceID: String?, agentSession: String?, terminalID: String?, callerWorkspace: String? = nil,
                        in topology: ControlTopology, method: String) throws -> Self {
        if let id = workspaceID {
            guard let workspace = topology.workspace(id: id) else {
                throw ControlError(code: "not_found", message: ControlStrings.format("control.error.targetNotFound", "No %1$@ matches %2$@", "workspace", id),
                                   data: ["param": "workspace_id"])
            }
            return Self(kind: .workspace, targetTab: try tab(in: workspace, topology: topology, method: method))
        }
        // An agent's tab opens beside its chat; action.run picks the pane (ControlCaller).
        if let session = agentSession {
           let caller = ControlCaller(agentSession: session, workspaceKey: callerWorkspace)
           guard let location = ControlCallerLocation.resolve(caller, in: topology) else {
               throw BrowserCallerTarget.missingCaller(caller)
           }
            return Self(kind: location.beside == nil ? .besideCallerNewColumn : .besideCaller, targetTab: nil)
        }
        if let terminal = terminalID, let tab = terminalTab(terminal, in: topology) {
            return Self(kind: .callerTerminal, targetTab: tab)
        }
        if topology.focus.paneID != nil { return Self(kind: .focusedPane, targetTab: nil) }
        // A page (Home, History) has no pane: the workspace under it, or,
        // when that is the Home workspace (drawn as the Home page, so a tab
        // there is never seen), the window's first other workspace.
        guard let workspace = pageWorkspace(in: topology) else { throw noPane(method) }
        return Self(kind: .windowWorkspace, targetTab: try tab(in: workspace, topology: topology, method: method))
    }

    /// The workspace a window that shows a page reveals a new tab in.
    static func pageWorkspace(in topology: ControlTopology) -> ControlWorkspaceInfo? {
        let window = topology.windows.first { $0.id == topology.focus.windowID || $0.publicID == topology.focus.windowID }
        let ids = [topology.focus.workspaceID].compactMap { $0 } + (window?.workspaceIDs ?? []) + topology.workspaces.map(\.id)
        return ids.lazy.compactMap { topology.workspace(id: $0) }.first { $0.kind != "home" && !$0.panes.allSatisfy(\.tabs.isEmpty) }
    }

    /// The tab of `terminal` (daemon id or public `term_…` id).
    static func terminalTab(_ terminal: String, in topology: ControlTopology) -> String? {
        topology.tabID(ofTerminal: terminal)
    }

    /// A tab of `workspace`'s pane for a new tab: the pane a window shows
    /// focused there, else the first screen's default pane, else its first
    /// pane with a tab.
    static func tab(in workspace: ControlWorkspaceInfo, topology: ControlTopology, method: String) throws -> String {
        var candidates: [ControlPaneInfo] = []
        for window in topology.windows where window.workspaceID == workspace.id {
            if let id = window.focusedPaneID, let pane = workspace.panes.first(where: { $0.id == id }) { candidates.append(pane) }
        }
        for screen in workspace.screens {
            if let id = screen.defaultPaneID, let pane = screen.panes.first(where: { $0.id == id }) { candidates.append(pane) }
            candidates += screen.panes
        }
        for pane in candidates {
            if let selected = pane.selectedTabID, pane.tabs.contains(where: { $0.id == selected }) { return selected }
            if let first = pane.tabs.first { return first.id }
        }
        throw noPane(method)
    }

    static func noPane(_ method: String) -> ControlError {
        ControlError(code: "unavailable", message: ControlStrings.format("control.error.openSplitNoPane",
                                                                         "%@: no pane can take the tab (open a workspace first)", method)).notRun()
    }
}
