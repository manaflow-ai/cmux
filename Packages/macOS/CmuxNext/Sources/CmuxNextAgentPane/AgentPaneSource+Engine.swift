import CmuxNextEngine
public import Foundation

/// The engine's web client as the agent pane's page: the built client in
/// `Contents/Resources/engine/web` (``EngineLocation/webRoot``), served under
/// `cmux-agent://engine/` by ``AgentPaneSchemeHandler`` (its own origin, beside the old
/// `cmux-agent://pane`). The page reaches the engine only through ``EngineBridge``, so its policy
/// allows no connection at all.
extension AgentPaneSource {
    /// The host the engine page loads from.
    public nonisolated static let engineHost = EngineBridge.pageHost
    /// `cmux-agent://engine`
    public nonisolated static let engineOrigin = "\(bundledScheme)://\(engineHost)"
    /// The engine page's content security policy, sent as a header with every engine file (the
    /// page document and its workers): only its own files, no connection (``EngineBridge`` carries
    /// the engine's traffic), inline styles for the boot splash, images and fonts from its own
    /// files and data URLs, workers from its own files and blobs.
    public nonisolated static let enginePolicy = "default-src 'self'; connect-src 'none'; script-src 'self'; "
        + "style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; font-src 'self' data:; worker-src 'self' blob:"

    /// The engine page's URL: the root route of ``engineOrigin`` (``engineFileURL(for:root:fileExists:)``
    /// serves `index.html` for it). Not `/index.html`: the client routes on the URL path, and
    /// `/index.html` is no route, so the pane opened on "Page not found". The query puts the client in
    /// embedded mode even before it sees the bridge.
    public nonisolated static let enginePageURL = URL(string: "\(engineOrigin)/?embed=cmux") ?? URL(fileURLWithPath: "/dev/null")

    /// The engine page's URL for a pane that opens on `target`: the page's first location is part
    /// of its initial state, read once at boot (`engine/apps/web/src/cmux/embed.ts`), so no landing
    /// of the page runs first and nothing corrects it later. A page of the client (`/usage`,
    /// `/settings/providers?instanceId=…`) is the URL path, where the router starts; a chat is the
    /// `thread` query, which the index route opens in place of its landing. No target, or one the
    /// URL cannot carry, is ``enginePageURL``.
    public nonisolated static func enginePageURL(for target: EnginePageTarget?) -> URL {
        let url: URL?
        switch target {
        case nil:
            return enginePageURL
        case .thread(let id):
            // The id's characters need no escaping in a query.
            guard isEngineThreadID(id) else { return enginePageURL }
            url = URL(string: "\(engineOrigin)/?embed=cmux&thread=\(id)")
        case .route(let route):
            // One absolute path on the origin with an optional query, as the page's own `navigate` accepts.
            let parts = route.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
            guard let path = parts.first.map(String.init), path.hasPrefix("/"), !path.hasPrefix("//"), route.utf8.count <= 2048,
                  !route.contains("\\"), !route.contains("#"), !route.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F })
            else { return enginePageURL }
            let query = parts.count > 1 ? String(parts[1]) : ""
            url = URL(string: "\(engineOrigin)\(path)?\(query.isEmpty ? "" : query + "&")embed=cmux")
        }
        return url.flatMap { isEnginePage($0) ? $0 : nil } ?? enginePageURL
    }

    private nonisolated static let engineThreadIDCharacters =
        CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.:-")

    /// An id the engine makes for a thread (the page accepts no other): letters, digits, `_ . : -`.
    nonisolated static func isEngineThreadID(_ id: String) -> Bool {
        (1...200).contains(id.utf8.count) && id.unicodeScalars.allSatisfy(engineThreadIDCharacters.contains)
    }

    /// True when `url` is a document of the engine page: ``engineOrigin`` with no port or user. The
    /// client routes inside its origin, so any path on it is the same page.
    nonisolated static func isEnginePage(_ url: URL?) -> Bool {
        guard let url else { return false }
        return url.scheme?.lowercased() == bundledScheme && url.host?.lowercased() == engineHost
            && url.port == nil && url.user == nil
    }

    /// The file `url` names in the engine's web folder `root`, nil for another origin or a path that
    /// leaves `root`. A path without a file there is the client's own route: it gets `index.html`
    /// (the client is a single page app). Never a language pack: the engine client has its own strings.
    nonisolated static func engineFileURL(for url: URL, root: URL, fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> URL? {
        guard isEnginePage(url) else { return nil }
        let base = root.standardizedFileURL.resolvingSymlinksInPath()
        let components = url.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !components.contains(where: { $0 == ".." || $0 == "." }) else { return nil }
        let index = base.appendingPathComponent("index.html")
        guard !components.isEmpty else { return index }
        let file = components.reduce(base) { $0.appendingPathComponent($1) }.standardizedFileURL.resolvingSymlinksInPath()
        guard file.path.hasPrefix(base.path + "/") else { return nil }
        if fileExists(file.path) { return file }
        // A missing asset (a name with an extension) fails; a route without one is the page.
        return file.pathExtension.isEmpty ? index : nil
    }

    /// The response headers for an engine file: the scheme handler's, with the engine policy on
    /// every file (the document's policy comes from this header, not a meta tag).
    nonisolated static func engineHeaders(for file: URL, length: Int) -> [String: String] {
        var headers = AgentPaneSchemeHandler.headers(for: file, length: length)
        headers["Content-Security-Policy"] = enginePolicy
        if file.pathExtension.lowercased() == "webmanifest" { headers["Content-Type"] = "application/manifest+json" }
        return headers
    }
}
