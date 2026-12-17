import Foundation

/// `browser.agents.openSignedOut` on `action.run` (``BrowserAgentSignedOut``): an agent's run that opens a
/// browser opens it in the Agents profile, and one that would open or act on a tab of a person's profile is
/// refused before it runs.
extension ControlRouter {
    /// The actions that open a browser tab in a profile the agent does not choose: the profile of the tab or
    /// pane they start from (a link's Open in New Tab, a split's browser, a bookmark), or the one they name
    /// (the `browserProfile.*` tab and window verbs, including moving or duplicating a tab into a profile, which reloads the
    /// agent's page with that profile's session). Refused for an agent while the setting is on, except a
    /// profile action that names the Agents profile.
    static func opensPersonBrowser(_ id: String) -> Bool {
        ["new.browser", "splitBrowser", "browser.link.openIn", "browser.image.openInNewTab", "browserProfile.newTab",
         "browserProfile.newWindow", "browserProfile.newWorkspace", "browserProfile.openLink", "browserProfile.moveTab",
         "browserProfile.duplicateTab", "reopenClosedBrowser", "newBrowserWorkspace", "bookmark.open"].contains { id.hasPrefix($0) }
    }

    /// The actions that act on an existing browser tab (what ``aimBrowserActionAtCaller(_:action:topology:)`` aims).
    /// Inspectors and Edit Source have no focus requirement, but still act on an existing browser.
    static func actsOnBrowser(_ action: ControlActionInfo) -> Bool {
        action.requires.contains("browserFocused")
            || (action.category == "browser" && action.requires.contains("webViewFocused"))
            || ["toggleBrowserDeveloperTools", "showBrowserJavaScriptConsole", "inspectBrowserElement", "browser.editSource"].contains(action.id)
    }

    /// `request` (its targets resolved) as `browser.agents.openSignedOut` lets the agent `call` comes from run
    /// it; unchanged when the setting is off or no agent sent it.
    static func signOutAgentBrowser(_ request: inout ControlActionRequest, action: ControlActionInfo, call: ControlCall) throws {
        guard let standing = BrowserAgentSignedOut(call) else { return }
        if opensBrowser(action.id) {
            var named: String?
            if case .string(let text)? = request.arguments["profile"] { named = text }
            request.arguments["profile"] = .string(try standing.agentTabProfile(named))
            return
        }
        if opensPersonBrowser(action.id) {
            if action.id.hasPrefix("browserProfile."), let profile = Self.namedProfile(request.arguments["browserProfile"]),
               BrowserAgentSignedOut.isAgentsProfile(profile) { return }
            throw standing.refusal(ControlStrings.format(
                "control.error.agentSignedOutAction",
                "browser.agents.openSignedOut is on: %@ would open a tab in your signed-in profile; an agent opens its own with `cmux browser open <url>` (it opens in the Agents profile)",
                action.id))
        }
        // No target: the action runs on the focused tab (an MCP run is never aimed at its caller).
        let topology = call.snapshot.topology
        let target = request.target ?? topology.focus.tabID.map { ControlTargetRef(kind: "tab", id: $0) }
        guard actsOnBrowser(action), let tab = browserTab(target, in: topology) else { return }
        try standing.check(profile: tab.browserProfileID, tab: tab.id)
    }

    /// The profile a `browserProfile` argument names: a `browser-profile` target's id (how the catalog
    /// validates it) or a plain string.
    static func namedProfile(_ value: ControlValue?) -> String? {
        switch value {
        case .target(let ref)?: ref.id
        case .string(let text)?: text
        default: nil
        }
    }

    /// The browser tab `target` names: the tab, or the tab a pane shows.
    static func browserTab(_ target: ControlTargetRef?, in topology: ControlTopology) -> ControlTabInfo? {
        guard let target else { return nil }
        switch target.kind {
        case "tab":
            return topology.tab(id: target.id).map(\.tab).flatMap { $0.kind == "browser" ? $0 : nil }
        case "pane":
            let pane = topology.pane(id: target.id)?.pane
            let shown = pane.flatMap { pane in pane.tabs.first { $0.id == pane.selectedTabID } }
            return shown?.kind == "browser" ? shown : nil
        default:
            return nil
        }
    }
}
