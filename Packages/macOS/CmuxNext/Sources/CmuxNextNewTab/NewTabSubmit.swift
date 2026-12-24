package import CmuxNextActions
package import CmuxNextAgentPane
package import CmuxNextBrowser
import CmuxNextDaemonService
import CmuxNextMacScreen
package import Foundation

/// `newTab.submit` (plans/cmux-next/new-tab.md section 5): the new tab
/// field's decision for the paths without a page (CLI `cmux tab
/// new-from-text`, its MCP tool, the palette). The same table as the field
/// (NewTabIntent), so a typed `!ls`, `github.com` or prompt opens the same
/// tab from any surface.
package nonisolated enum NewTabSubmit: Equatable {
    /// Nothing typed: the new tab page itself.
    case page
    /// `!` first: a terminal with the command typed, never run.
    case terminal(command: String)
    case browser(URL)
    /// A prompt: an agent chat that sends it, on `harness` when given.
    case chat(prompt: String, harness: String?)
    /// Nothing opens; the person reads why (a pairing link: Mac Screen's refusal).
    case refused(String)

    package static let action: ActionID = "newTab.submit"

    /// Only the page and a user invocation may follow a link. Commands and
    /// prompts discussing a link keep their meaning. Never web-search one.
    package static func routesAppLink(_ text: String, kind: AgentPaneTabKind, search: Bool) -> Bool {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard kind != .terminal, query.first != NewTabIntent.terminalPrefix,
              !BrowserURLResolver.containsPairingLink(query) else { return false }
        if kind == .browser || search { return BrowserURLResolver.containsCmuxLink(query) }
        return BrowserURLResolver.startsWithCmuxLink(query)
    }

    /// `search` is the explicit web-search choice (the field's search row).
    /// `fixesHostTypos`: the user typed the text (the palette), so a
    /// top-level-domain typo is fixed as the omnibar fixes it
    /// (`OmniboxResolver.commitTypoFix`); never for CLI, MCP or scripts.
    package static func plan(text: String, search: Bool, agent: String?, resolver: OmniboxResolver,
                     home: URL? = FileManager.default.homeDirectoryForCurrentUser, fixesHostTypos: Bool = false) -> NewTabSubmit {
        let intent = NewTabIntent.classify(text, home: home)
        switch intent {
        case .url, .prompt:
            // User submissions already had a chance to navigate. A script or
            // tool must not turn a local link into a browser URL or a search.
            if routesAppLink(text, kind: .agent, search: search) { return .refused(RefusalStrings.linkNotRecognized(text)) }
            if fixesHostTypos, !search, let fixed = resolver.commitTypoFix(for: text) { return .browser(fixed) }
        case .none, .terminal, .refused:
            break
        }
        switch intent {
        case .none: return .page
        case .refused: return .refused(MacScreenPages.pairingLinkRefusal)
        case .terminal(let command): return .terminal(command: command)
        case .url(let address) where !search: return URL(string: address).map(NewTabSubmit.browser) ?? .page
        case .prompt(let prompt) where !search: return .chat(prompt: prompt, harness: agent.flatMap { $0.isEmpty ? nil : $0 })
        case .url, .prompt:
            let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return resolver.searchEngine.searchURL(for: query).map(NewTabSubmit.browser) ?? .page
        }
    }
}

package extension NewTabSubmit {
    static func browserURL(_ request: AgentPaneOpenTab, resolver: OmniboxResolver) -> URL? {
        let text = request.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return request.search
            ? resolver.searchEngine.searchURL(for: text)
            : ChromiumInternalURL(typed: text)?.url ?? resolver.commitTypoFix(for: text) ?? resolver.destination(for: request.text)?.url
    }

    @MainActor
    static func plan(_ invocation: ActionInvocation, resolver: OmniboxResolver, registry: ActionRegistry, linkScheme: String) -> NewTabSubmit? {
        let text = invocation.arguments["text"]?.stringValue ?? ""
        let search = invocation.arguments["search"]?.boolValue == true
        if invocation.origin == .user, routesAppLink(text, kind: .agent, search: search),
           openTyped(text, registry: registry, linkScheme: linkScheme) { return nil }
        return plan(text: text, search: search, agent: invocation.arguments["agent"]?.stringValue,
                        resolver: resolver, fixesHostTypos: invocation.origin == .user)
    }

    /// A page submission may go to a cloud machine. Handle local links
    /// and pairing refusals here before dispatching to any target.
    @MainActor
    static func handlePageLink(_ text: String, kind: AgentPaneTabKind, search: Bool, registry: ActionRegistry, linkScheme: String) -> Bool {
        if let refusal = MacScreenPages.pairingLinkRefusal(for: text) {
            registry.refuse(refusal)
            return true
        }
        return routesAppLink(text, kind: kind, search: search) && openTyped(text, registry: registry, linkScheme: linkScheme)
    }

    /// Classify before choosing a pane, so native Browser picks keep the submission table's commands,
    /// searches and typo fixes. Explicit Terminal picks keep their Run intent.
    static func nativeRequest(text: String, kind: AgentPaneTabKind, search: Bool, cwd: String?, resolver: OmniboxResolver) -> AgentPaneOpenTab? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var request = AgentPaneOpenTab(kind: kind, text: trimmed, cwd: cwd, search: search, run: kind == .terminal, picked: true)
        guard kind == .browser, !trimmed.isEmpty else { return request }
        switch plan(text: trimmed, search: search, agent: nil, resolver: resolver, fixesHostTypos: true) {
        case .terminal(let command): request.kind = .terminal; request.text = command
        case .chat: request.search = true
        case .browser(let url): request.text = url.absoluteString; request.search = false
        case .refused: return nil
        case .page: break
        }
        return request
    }

    /// Whether what this submission opens is a tool that goes beside the chat, never into the chat dock: a
    /// terminal or a browser. The page, a chat and a refusal stay where they were asked for.
    var opensBesideChat: Bool {
        switch self {
        case .terminal, .browser: true
        case .page, .chat, .refused: false
        }
    }

    /// ``opensBesideChat`` for a submission from `origin`: only a person's moves beside the chat; a script's
    /// (CLI `tab new-from-text`, MCP) opens in the pane it named.
    func opensBesideChat(origin: ActionOrigin) -> Bool { origin == .user && opensBesideChat }

    /// The `openBrowser` run that opens `url` for `invocation`: the same
    /// target and origin, so openBrowser's guard (agents never open
    /// Chromium's own pages, CLI/MCP/script tabs are agent-driven) covers
    /// this action too.
    static func browserInvocation(_ url: URL, from invocation: ActionInvocation) -> ActionInvocation? {
        ActionInvocation(target: invocation.target, arguments: ["url": .string(url.absoluteString)],
                         origin: invocation.origin, focusRequested: invocation.focusRequested, keyContext: invocation.keyContext)
    }
}
