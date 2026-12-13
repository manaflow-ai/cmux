import AppKit
import CmuxNextPages
import Foundation

extension AgentPaneSource {
    /// Whether `url` is the page document itself, the only one the pane's main frame shows: the
    /// bundled page (``isTrusted(_:)`` already names its one path), or the dev server's root path
    /// on its exact origin (any query or fragment). A link relative to the page resolves to its
    /// origin, so without the path rule it would replace the page. A query is allowed here and not
    /// on the page host (PageDescriptor.isEntryDocument): a dev-server page may carry one, a bundled page never does.
    nonisolated func isPageDocument(_ url: URL) -> Bool {
        guard isTrusted(url) else { return false }
        guard case .devServer(let root) = self else { return true }
        func path(_ url: URL) -> String {
            let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? url.path
            return path.isEmpty ? "/" : path
        }
        let target = path(url), base = path(root)
        // The unified webviews dev server (`CMUX_NEXT_AGENT_PANE_DEV_URL=http://127.0.0.1:<port>/`)
        // redirects its root index page to `/agent-pane/` for the agent pane (`webviews/dev-server/plugins.ts`).
        return target == base || (base == "/" && (target == "/agent-pane/" || target == "/agent-pane/index.html"))
    }
}

extension AgentPaneNavigation {
    /// Opens a clicked link outside the pane: only an http(s) URL with a host and no user name or
    /// password, and only by spending a real user gesture in the pane (``AgentPaneUserGestures``,
    /// which page script cannot record), so WebKit's link-activated flag is never the only proof.
    /// True when it opened.
    /// A cmux app link (``isCmuxAppLink(_:)``) spends the gesture too and goes to `openApp`, the
    /// app's own `link.open` (``LinkRouter/appLink``), with the tab that contained the link.
    @MainActor static func openOutside(_ url: URL, gestures: AgentPaneUserGestures,
                                       sourceTab: @autoclosure () -> String? = nil, open: (URL) -> Void,
                                       openApp: (URL, LinkRouter.Click) -> Bool = { LinkRouter.shared.appLink($0, $1) }) -> Bool {
        if isCmuxAppLink(url) {
            guard gestures.consume() else { return false }
            return openApp(url, .init(source: sourceTab()))
        }
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.user == nil, url.password == nil, url.host?.isEmpty == false,
              gestures.consume() else { return false }
        open(url)
        return true
    }
}

extension AgentPaneView {
    /// The shared click path for both web hosts and the context menu.
    @discardableResult
    func openOutside(_ url: URL, modifiers: NSEvent.ModifierFlags) -> Bool {
        AgentPaneNavigation.openOutside(url, gestures: model.transport.gestures, sourceTab: LinkRouter.shared.sourceTab(self),
                                        open: { openURL($0, modifiers) })
    }
}

extension AgentPaneNavigation {
    /// Whether `url` is a cmux app link a reply may draw and a click hands to the app: the `cmux`
    /// scheme or a build's `cmux-…` one, a workspace, pane, tab, session, Chief or agent host, and no user
    /// name, password or port. The app parses the ids again (DeepLink.parse) and opens nothing else.
    /// The pane's own scheme (`cmux-agent://pane/…`, its page and media) is never one (media-safety R7).
    /// A Settings link (`cmux://settings/connections/github`) is one, so the link an agent hands the
    /// person opens that setting in the window's Settings tab (ask-073fa3e7ff: "just give me the link").
    nonisolated static func isCmuxAppLink(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "cmux" || scheme.hasPrefix("cmux-"),
              scheme != AgentPaneSource.bundledScheme,
              url.user == nil, url.password == nil, url.port == nil,
              let host = url.host?.lowercased() else { return false }
        return ["workspace", "pane", "tab", "session", "chief", "agent", "group", "settings"].contains(host)
    }
}
