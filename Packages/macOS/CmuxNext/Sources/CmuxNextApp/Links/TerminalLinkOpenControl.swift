import AppKit
import CmuxNextCompat
import CmuxNextControl
import CmuxNextPages
import CmuxNextSettings

/// `browser.open_link` (`cmux open --link`, the bundled `cmux-open-url` a cmux terminal's
/// `BROWSER` names, and its `open` / `xdg-open` shims): opens a URL a terminal program asked a
/// browser for, where `terminal.linkOpener` says (``TerminalLinkOpener``).
///
/// Params:
/// - `url` (required): an absolute http or https URL. Never put in a reply, an error or a log.
/// - `callers`: the process names of the program that asked and its parents (`aws`, `gh`),
///   which `caller:` rules match.
/// - `terminal_id`: the caller's terminal (`CMUX_TUI_TERMINAL_ID`), else `caller`, an agent (``ControlCall/linkSourceTab(terminal:tab:)``).
///   A cmux target opens from its tab (`layout.linkPlacement`); one no tab shows refuses it with `not_found`.
/// - `focus` (default false): false opens the tab without taking the keyboard from the terminal.
/// - `target`: a target that wins over the setting (`cmux`, `system`, `chrome@Work`), as a
///   `command:` hook prints it; a `command:` target is refused here.
/// - `origin`, `after`: as every CLI request.
///
/// With `browser.agents.openSignedOut` on, a link an agent asks for (``BrowserAgentSignedOut``: its caller names
/// an agent session or the agent it runs under, or its terminal runs one, or `callers` names an agent's program)
/// opens in the Agents profile, signed in nowhere, through `openBrowser` (``openSignedOut``), never in the
/// person's profile as their click would; the reply says `profile: agent`.
///
/// A sign-in or device-code page (`SignInPage`) that no rule matches opens in cmux whatever the
/// default target, while `browser.openSignInPagesInCmux` is on (the default).
///
/// The default target `cmux` follows the link rule (`browser.openLinksInCmuxBrowser`, the host
/// list, `browser.urlsToAlwaysOpenExternally`), as a click on the link in the terminal would; a
/// rule or a `target` that names cmux opens a cmux browser tab whatever that rule says (unless the
/// cmux browser is off). The reply names the target (`cmux`, `system`, `app`, `command`) and the
/// rule that matched; a `command` reply carries the command for the CLI to run in the caller's shell.
enum TerminalLinkOpenControl {
    static let parameters: Set<String> = ["url", "callers", "terminal_id", "caller", "focus", "target", "origin", "after"]

    static func methods(services: AppServices, router: ControlRouter? = nil) -> [ControlMethod] {
        [
            .offeringLinkToPhone("browser.open_link", parameters: parameters, daemon: services.daemon) { [weak services, weak router] call in
                let params = call.params
                if let unknown = params.keys.sorted().first(where: { !parameters.contains($0) }) {
                    throw ControlError.invalidParams("browser.open_link does not take params.\(unknown)")
                }
                guard let text = params["url"]?.stringValue, let url = URL(string: text),
                      ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host?.isEmpty == false else {
                    throw ControlError.invalidParams("browser.open_link needs params.url, an absolute http or https URL")
                }
                let callers = params["callers"]?.arrayValue?.compactMap(\.stringValue) ?? []
                let setting = services?.settings?.snapshot.terminalLinkOpener ?? .fallback
                let decision: TerminalLinkOpener.Decision
                if let forced = params["target"]?.stringValue {
                    guard let target = TerminalLinkOpenerTarget(forced), target.kind != "command" else {
                        throw ControlError.invalidParams("params.target must be cmux, system, a browser or app:<name>, not a command")
                    }
                    decision = .init(target: target, rule: nil)
                } else {
                    decision = setting.decide(url, callers: callers, routing: services?.settings?.snapshot.linkRouting ?? .fallback)
                }
                let explicit = params["target"] != nil || decision.rule != nil
                let (terminal, terminalSource) = try call.terminalTab()
                let background = params["focus"]?.boolValue != true
                var reply: [String: JSONValue] = ["target": .string(decision.target.kind)]
                if let rule = decision.rule {
                    reply["rule"] = .number(Double(rule))
                    reply["rule_text"] = .string(setting.rules[rule].text)
                }
                switch decision.target {
                case .cmux:
                    // An agent's link (`open URL` in its shell) under `browser.agents.openSignedOut`: the Agents
                    // profile, never the person's signed-in one, whatever opened the URL.
                    if let agent = BrowserAgentSignedOut(call), LinkRouter.shared.opensInCmux(url, explicit: explicit) {
                        return try openSignedOut(url, agent: agent, call: call, terminal: terminal, terminalSource: terminalSource,
                                                 background: background, router: router, reply: reply)
                    }
                    guard let opened = LinkRouter.shared.openTerminalLink(url, terminal: terminal, source: try call.linkSourceTab(terminal: terminal, tab: terminalSource), explicit: explicit,
                                                                          background: background) else {
                        throw ControlError(code: "not_found", message: "params.terminal_id names no open terminal; nothing was opened")
                    }
                    reply["opened_in"] = .string(opened == .system ? "system" : "cmux")
                case .system:
                    LinkRouter.shared.open(url, in: .system)
                    reply["opened_in"] = "system"
                case .app:
                    guard let launch = decision.target.launch(for: url), let app = LinkMenu.application(named: launch.app) else {
                        throw ControlError(code: "not_found", message: "terminal.linkOpener names an app that is not installed")
                    }
                    open(url, launch: launch, app: app)
                    reply["opened_in"] = .string(app.deletingPathExtension().lastPathComponent)
                case .command(let command):
                    reply["command"] = .string(command)
                }
                return .value(.object(reply))
            },
        ]
    }

    /// Opens an agent's link in the Agents profile (`browser.agents.openSignedOut`): `openBrowser` with
    /// `profile: agent`, through `action.run`, placed where the link would go. An agent chat's (its caller names
    /// its session or a Chief turn, and no terminal) opens beside its chat; a terminal's beside that terminal, as
    /// a Cmd-click there would; one that names neither, from the focused pane. A named terminal that no tab
    /// shows opens nothing (`not_found`), as for every cmux link (#29224).
    @MainActor
    static func openSignedOut(_ url: URL, agent: BrowserAgentSignedOut, call: ControlCall, terminal: String?, terminalSource: String?,
                              background: Bool, router: ControlRouter?, reply: [String: JSONValue]) throws -> ControlReply {
        let source = try call.linkSourceTab(terminal: terminal, tab: terminalSource)
        if terminal != nil, source == nil {
            throw ControlError(code: "not_found", message: "params.terminal_id names no open terminal; nothing was opened")
        }
        guard let router else { throw ControlError(code: "unavailable", message: "browser.open_link: the control router is gone") }
        var params: [String: JSONValue] = [
            "action": "openBrowser", "args": .object(try agent.agentTabArguments(["url": .string(url.absoluteString)])),
            "wait": true, "focus": false, "background": .bool(background),
            "origin": .string(call.params["origin"]?.stringValue ?? "script"),
        ]
        if let terminal, let source {
            // Beside the caller's terminal (TabLifecycle.newBrowser's terminal placement).
            params["target"] = .string("tab:" + source)
            params["caller"] = ["terminal_id": .string(terminal), "agent": .string(agent.agent)]
        } else if let caller = call.params["caller"], source != nil {
            // Beside the agent's chat (ControlRouter.placeBesideCaller).
            params["caller"] = caller
        }
        var reply = reply
        reply["opened_in"] = "cmux"
        reply["profile"] = .string(BrowserAgentSignedOut.profileName)
        let request = ControlRequest(id: call.request.id, method: "action.run", params: params)
        return .followUp { [reply] in
            switch await router.handle(request, connection: call.connection) {
            case .success: return .object(reply)
            case .failure(let error): throw error
            }
        }
    }

    /// Opens `url` with `app`: a plain open, or a launch with the profile arguments, which carry the URL.
    private static func open(_ url: URL, launch: TerminalLinkOpenerLaunch, app: URL) {
        guard !launch.arguments.isEmpty else {
            LinkRouter.shared.open(url, withApplicationAt: app)
            return
        }
        LinkRouter.shared.record("app:\(app.deletingPathExtension().lastPathComponent):\(launch.arguments.joined(separator: " "))")
        #if DEBUG
        if LinkRouter.shared.recordsExternalOpens { return }
        #endif
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.arguments = launch.arguments
        configuration.createsNewApplicationInstance = launch.newInstance
        configuration.activates = true
        NSWorkspace.shared.openApplicationInBackground(at: app, configuration: configuration)
    }
}
