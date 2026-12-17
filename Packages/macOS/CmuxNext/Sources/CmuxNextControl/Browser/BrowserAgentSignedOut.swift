public import CmuxNextSettings
public import Foundation

/// `browser.agents.openSignedOut` (RFD 0125 D7.1) for every door an agent has into the cmux browser: one
/// request's standing under it, the agent the request comes from while the setting is on.
///
/// With the setting on, an agent's browser work happens in the Agents profile, signed in nowhere:
///
/// - a tab an agent opens (`openBrowser` run by an agent, `browser.open_split`, `browser.page.new_tab`,
///   and a link it asks a browser for: `browser.open_link`, which the `BROWSER`, `open` and `xdg-open`
///   shims of a cmux terminal send) opens in the Agents profile, whatever the workspace's profile, the
///   link rules or a `target` say;
/// - an agent never names a person's profile for its tab (`profile`): refused, `agent_signed_out`;
/// - an agent's page call (`browser.page.*`) and existing-browser action never reach a tab of a person's
///   profile: refused, `agent_signed_out`, with the way to open its own tab.
///
/// Before, an agent that ran `open "https://mail.google.com/mail/?view=cm&..."` in a cmux terminal got a tab in
/// the person's signed-in profile, routed as the person's click, and the page acted on load with the person's
/// session (a Gmail draft saved in their account) with no browser tool at all.
///
/// Who is an agent (``agent(of:topology:)``): the request names an acpmux agent session or a Chief turn
/// (`caller`), says it runs under an agent (`caller.agent`, the CLI's reading of its environment and parent
/// processes; `agent`, the name a page call's cursor shows), comes over MCP (`origin: mcp`), names an agent's
/// program among the processes that opened a link (`callers`), or comes from a terminal the topology shows an
/// agent running in (its hooks report it) or that is an agent chat's shell. Off (the default), nothing here changes anything.
public struct BrowserAgentSignedOut: Sendable, Equatable {
    /// The error code of every refusal.
    public static let refusalCode = "agent_signed_out"

    /// The page calls an agent may make on a tab of a person's profile: they list, place, show or close tabs
    /// and read only a tab's address and title, never its page, cookies or storage.
    static let tabOnlyPageMethods: Set<String> = [
        "browser.page.tabs", "browser.page.new_tab", "browser.page.select_tab", "browser.page.close",
        "browser.page.state", "browser.page.mirror", "browser.page.right",
    ]

    /// The `openBrowser` profile value of the Agents profile.
    public static let profileName = BrowserPageService.agentBrowserProfileName

    /// The programs of coding agents: a `browser.open_link` whose `callers` (the opener's parent processes, which
    /// the `BROWSER` and `open` shims read) name one is an agent's, whatever its environment says.
    static let agentPrograms: Set<String> = [
        "claude", "codex", "opencode", "gemini", "cursor-agent", "aider", "amp", "goose", "droid", "qwen", "crush", "acpmux",
    ]

    /// The agent the request comes from (`claude`, `Chief`, `mcp`, `agent` when only its session is known).
    public let agent: String

    public init(agent: String) {
        self.agent = agent
    }

    /// `call`'s standing: nil while the setting is off, or when nothing says an agent sent it.
    public init?(_ call: ControlCall) {
        self.init(settings: call.snapshot.settings, params: call.params, topology: call.snapshot.topology)
    }

    /// The standing of a request with `params` under `settings` (the loaded cmux.json) and `topology`.
    public init?(settings: JSONValue?, params: [String: JSONValue], topology: ControlTopology) {
        guard Self.isOn(settings), let agent = Self.agent(of: params, topology: topology) else { return nil }
        self.agent = agent
    }

    /// Whether `browser.agents.openSignedOut` is on in `settings`; off when unset or not a bool.
    public static func isOn(_ settings: JSONValue?) -> Bool {
        settings?.value(at: AgentMouseSetting.openSignedOutPath)?.boolValue ?? AgentMouseSetting.openSignedOutDefault
    }

    /// The agent a request comes from, or nil when nothing says an agent sent it (the person, or the person's
    /// own script). A malformed `caller` reads as none here; the method's own parsing refuses it.
    public static func agent(of params: [String: JSONValue], topology: ControlTopology) -> String? {
        let caller = try? ControlCaller(params)
        if caller?.homeChat == true { return "Chief" }
        if let named = caller?.agent ?? nonEmpty(params["agent"]?.stringValue) { return named }
        if caller?.agentSession != nil { return "agent" }
        if params["origin"]?.stringValue == "mcp" { return "mcp" }
        if let program = params["callers"]?.arrayValue?.compactMap({ $0.stringValue?.lowercased() }).first(where: agentPrograms.contains) {
            return program
        }
        // An agent running in the caller's terminal (its hooks report it), or the shell of an agent chat.
        for terminal in [caller?.terminalID, nonEmpty(params["terminal_id"]?.stringValue)].compactMap({ $0 }) {
            guard let id = topology.tabID(ofTerminal: terminal), let tab = topology.tab(id: id)?.tab else { continue }
            if let agent = nonEmpty(tab.agent) { return agent }
            if nonEmpty(tab.agentSessionID) != nil { return "agent" }
        }
        return nil
    }

    /// The `openBrowser` profile of this agent's tab: the Agents profile (`agent`). `named`, the profile the
    /// agent asked for, is refused when it is another one.
    public func agentTabProfile(_ named: String?) throws -> String {
        if let named = Self.nonEmpty(named), !Self.isAgentsProfile(named) {
            throw refusal(ControlStrings.text(
                "control.error.agentSignedOutProfile",
                "browser.agents.openSignedOut is on: an agent's tab opens only in the Agents profile; omit profile"))
        }
        return Self.profileName
    }

    /// `openBrowser` `args` with this agent's profile (``agentTabProfile(_:)``).
    public func agentTabArguments(_ args: [String: JSONValue]) throws -> [String: JSONValue] {
        var args = args
        args["profile"] = .string(try agentTabProfile(args["profile"]?.stringValue))
        return args
    }

    /// Refuses this agent's call on tab `id` of browser profile `profile` unless that is the Agents profile
    /// (nil: the topology does not say, which passes, as ``BrowserPageService/isAgentProfile(_:)`` reads it).
    public func check(profile: String?, tab id: String) throws {
        guard !BrowserPageService.isAgentProfile(profile) else { return }
        throw refusal(ControlStrings.format(
            "control.error.agentSignedOutTab",
            "browser.agents.openSignedOut is on: tab %@ is in your signed-in profile, which agents do not use; open your own tab with `cmux browser open <url>` (it opens in the Agents profile)",
            id), tab: id)
    }

    /// The refusal, naming the agent and, when there is one, the tab. Nothing ran.
    public func refusal(_ message: String, tab: String? = nil) -> ControlError {
        var data: [String: JSONValue] = ["agent": .string(agent), "setting": "browser.agents.openSignedOut"]
        if let tab { data["tab"] = .string(tab) }
        return ControlError(code: Self.refusalCode, message: message, data: .object(data)).notRun()
    }

    /// `browser.open_link` for this agent (the `open`, `xdg-open` and `BROWSER` shims of its shell, `cmux open --link`):
    /// the link opens in the Agents profile, never as the person's click in their signed-in profile, nor in the
    /// system browser or an app (where the person is signed in too), whatever `terminal.linkOpener`, the link
    /// rules or a `target` say. `openBrowser` with `profile: agent`, through `action.run`, placed where the link
    /// would go: an agent chat's (its caller names its session or a Chief turn, and no terminal) beside its chat;
    /// a terminal's beside that terminal, as a Cmd-click there would; one that names neither, from the focused pane.
    ///
    /// Every failure (the cmux browser off, a named terminal no tab shows, the run refused) carries
    /// ``noFallbackData``: the shims then exit with it instead of handing the link to the system browser.
    /// The run does not wait for the page (`wait: false`), so the answer comes inside `browser.open_link`'s
    /// deadline even on a cold browser start.
    ///
    /// `terminal` and `terminalSource` are ``ControlCall/terminalTab(_:)``'s; `reply` the answer so far, which gets
    /// `opened_in: cmux` and `profile: agent`. The App's `TerminalLinkOpenControl` calls it for every target.
    public func openLink(_ url: URL, call: ControlCall, terminal: String?, terminalSource: String?, background: Bool,
                         browserEnabled: Bool, router: ControlRouter?, reply: [String: JSONValue]) throws -> ControlReply {
        guard browserEnabled else {
            throw refusal(ControlStrings.text(
                "control.error.agentSignedOutBrowserOff",
                "browser.agents.openSignedOut is on and the cmux browser is off: an agent's link opens only in the cmux browser's Agents profile; nothing was opened"))
        }
        let source = try call.linkSourceTab(terminal: terminal, tab: terminalSource)
        if terminal != nil, source == nil {
            throw withoutFallback(ControlError(code: "not_found", message: "params.terminal_id names no open terminal; nothing was opened"))
        }
        guard let router else {
            throw withoutFallback(ControlError(code: "unavailable", message: "browser.open_link: the control router is gone"))
        }
        var params: [String: JSONValue] = [
            "action": "openBrowser", "args": .object(try agentTabArguments(["url": .string(url.absoluteString)])),
            "wait": false, "focus": false, "background": .bool(background),
            "origin": .string(call.params["origin"]?.stringValue ?? "script"),
        ]
        if let terminal, let source {
            // Beside the caller's terminal (TabLifecycle.newBrowser's terminal placement).
            params["target"] = .string("tab:" + source)
            params["caller"] = ["terminal_id": .string(terminal), "agent": .string(agent)]
        } else if let caller = call.params["caller"], source != nil {
            // Beside the agent's chat (ControlRouter.placeBesideCaller).
            params["caller"] = caller
        }
        var reply = reply
        reply["opened_in"] = "cmux"
        reply["profile"] = .string(Self.profileName)
        let request = ControlRequest(id: call.request.id, method: "action.run", params: params, callerApp: call.request.callerApp)
        return .followUp { [reply, self] in
            switch await router.handle(request, connection: call.connection) {
            case .success: return .object(reply)
            case .failure(let error): throw withoutFallback(error)
            }
        }
    }

    /// The `data` member every failure of an agent's ``openLink(_:call:terminal:terminalSource:background:browserEnabled:router:reply:)``
    /// carries: `cmux open --link` exits 4 on it and the `open` shims do not fall back to the system browser.
    public static let noFallbackData: (key: String, value: String) = ("setting", "browser.agents.openSignedOut")

    /// `error` with ``noFallbackData`` and this agent's name in its `data`.
    func withoutFallback(_ error: ControlError) -> ControlError {
        var error = error
        var data = error.data?.objectValue ?? [:]
        data[Self.noFallbackData.key] = .string(Self.noFallbackData.value)
        data["agent"] = .string(agent)
        error.data = .object(data)
        return error
    }

    /// `method` refusing an agent's page call on a tab of a person's profile while the setting is on. The tab
    /// is the one the call resolves to (``BrowserPageService/tab(_:)``); a call that names none the body reports.
    static func guarding(_ method: ControlMethod) -> ControlMethod {
        guard method.name.hasPrefix("browser.page."), !tabOnlyPageMethods.contains(method.name) else { return method }
        return method.wrappingAsync { call, body in
            if let standing = Self(call), let tab = try? BrowserPageService.tab(call) {
                try standing.check(profile: tab.browserProfileID, tab: tab.id)
            }
            return try await body(call)
        }
    }

    /// Whether `profile` (an `openBrowser` profile value) names the Agents profile.
    public static func isAgentsProfile(_ profile: String) -> Bool {
        [BrowserPageService.agentBrowserProfileName, BrowserPageService.agentBrowserProfileID].contains(profile.lowercased())
    }

    private static func nonEmpty(_ text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }
}
