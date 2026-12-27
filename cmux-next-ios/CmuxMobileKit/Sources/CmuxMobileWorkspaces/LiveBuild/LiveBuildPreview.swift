#if os(iOS)
import CmuxMobileModel
import Foundation

/// Which of a workspace's tabs Live Build shows as the app being built: a dev server's page or
/// the Mac's simulator. Pure, so the choice is tested without a screen.
// lint:allow namespace-type -- pure helpers
enum LiveBuildPreview {
    /// Every tab the person may pick as the app: web pages and simulators, in the Mac's order.
    static func candidates(_ tabs: [WorkspaceTab]) -> [WorkspaceTab] {
        tabs.filter { ($0.kind == .browser || $0.kind == .simulator) && !$0.isProvisional }
    }

    /// The app an agent builds runs in a simulator or on the Mac's own `localhost`, a LAN or a
    /// tailnet address. A public page (docs, GitHub) is never picked by itself.
    static func looksLikeTheApp(_ tab: WorkspaceTab) -> Bool {
        switch tab.kind {
        case .simulator: return true
        case .browser:
            guard let url = tab.url else { return false }
            let reach = PhoneReach(url)
            return reach == .macLoopback || reach == .privateNetwork || BrowserPagePlacement.isMacHTMLFile(url)
        default: return false
        }
    }

    /// The tab to show now. A tab that looks like the app and opened since (`known` lacks it, as
    /// when the agent starts the dev server) takes over; else the tab shown stays while it is
    /// open; else the newest that looks like the app. Nil: nothing is running yet.
    static func pick(_ tabs: [WorkspaceTab], shown: String?, known: Set<String>) -> String? {
        let candidates = candidates(tabs)
        let apps = candidates.filter(looksLikeTheApp)
        if let opened = apps.last(where: { !known.contains($0.id) }) { return opened.id }
        if let shown, candidates.contains(where: { $0.id == shown }) { return shown }
        return apps.last?.id
    }

    /// The tabs seen by now: one still blank is not, so it takes over when its address arrives.
    static func seen(_ tabs: [WorkspaceTab]) -> [String] { candidates(tabs).filter(looksLikeTheApp).map(\.id) }

    /// The address typed in the empty state: `5173` and `:5173` are ports on the Mac.
    static func address(_ text: String) -> URL? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = text.hasPrefix(":") ? String(text.dropFirst()) : text
        if let port = UInt16(digits), port > 0 { return URL(string: "http://localhost:\(port)") }
        return BrowserTabModel.url(for: text)
    }

    /// Whether a page's scripts carry a dev server's own live update client (Vite, Next.js,
    /// webpack, Parcel, LiveReload): it applies an edit by itself, keeping the page's state, so
    /// Live Build must not reload over it.
    static func updatesItself(scripts: [String]) -> Bool {
        let clients = ["/@vite/client", "/@react-refresh", "react-refresh", "hmr-client", "webpack-hmr", "__webpack_hmr",
                       "webpack-dev-server", "sockjs-node", "livereload.js", "browser-sync", "/_next/static/chunks/webpack.js?v="]
        return scripts.contains { script in clients.contains { script.contains($0) } }
    }
}
#endif
