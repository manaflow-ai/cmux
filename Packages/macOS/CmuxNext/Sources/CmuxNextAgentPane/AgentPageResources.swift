import CmuxNextPages
import CmuxNextSettings
import Foundation

/// One agent page's generated resources: its granted media (``AgentPageMediaResource``, the app's
/// one table), the chart and diagram libraries at `__lib/` (the markdown viewer's bundled Ondine,
/// Mermaid and Vega, which the chat's charts load as same-origin scripts), and its chat's drawn copy at `__snapshot/chat.js` (``AgentPaneChatSnapshots``), the
/// script the document runs before its bundle. Per page, because the copy is the chat's this page
/// shows: `session` is read when the document asks, so a restored tab's chat (its model's session
/// from the moment it was made) answers, and a page that shows no chat yet answers null.
@MainActor
final class AgentPageResources: PageDynamicResourceSource, PageRangedResourceSource, PageReadyResourceSource,
    PageDetachedResourceSource {
    private let session: @MainActor () -> String?
    private let allowed: @MainActor () -> Bool
    /// The markdown viewer's bundled libraries (`Resources/markdown-viewer`), served at `__lib/`
    /// for the chat's charts and diagrams; nil when the app has none.
    let libraries: URL?
    /// The theme key the page would get now (``AgentPageEvent/theme(_:surface:)``'s `key`), nil
    /// until the pane sets it: the page draws its copy only under the theme it was drawn in.
    var themeKey: @MainActor () -> String? = { nil }
    /// The pane's own theme values the page would get now (``AgentPageEvent/theme(_:surface:)``'s
    /// `agent`), nil until the pane sets it: a copy drawn under another theme takes their colors.
    var agentTheme: @MainActor () -> JSONValue? = { nil }
    /// The page's app sections, whose bundle images it serves under `__appbundle/` (``AppsPanelsPageProvider``).
    weak var appBundles: (any PageDynamicResourceSource)?
    /// The page's `chat.rows.*` provider, wired from `AgentPaneShared`.
    weak var chatRows: AgentPaneChatRows?

    /// - Parameters:
    ///   - session: The chat the page shows now, nil for none.
    ///   - allowed: Whether that chat may keep its copy (false in an incognito window).
    ///   - libraries: The chart and diagram libraries' folder (the app's by default; a test passes the repository's).
    init(session: @escaping @MainActor () -> String?, allowed: @escaping @MainActor () -> Bool,
         libraries: URL? = Bundle.main.resourceURL.map(PageDescriptor.markdownLibraries(inAppResources:))) {
        self.session = session
        self.allowed = allowed
        self.libraries = libraries
        // The chat's copy and retained tail are read concurrently from when the page is made, while
        // its document loads: at launch the main thread is busy, and the request then waits on no disk
        // read or `chat.tail.get` IPC round trip of its own.
        if let chat = session(), !chat.isEmpty {
            aheadGeneration = AgentPaneTailCache.shared.generation
            // task-owner: one bounded disk read pair per page made; kept until the document asks for it
            ahead = (chat, Task { [weak self] in
                let cache = AgentPaneTailCache.shared
                async let keptRead = cache.snapshots.snapshot(for: chat)
                let cachedTail = cache.tail(for: chat)
                let tailValue: JSONValue? = if let cachedTail { cachedTail } else { await cache.diskTail(for: chat) }
                let result = (kept: await keptRead, tail: tailValue)
                // Kept only while no request took the read ahead: a request that took it already
                // has this copy, and holding it after would serve it to a later document.
                if let self, self.ahead != nil { self.read = (chat, result.kept, result.tail) }
                return result
            })
        }
    }

    /// The copy and retained tail being read ahead for the chat the page showed when made, and once
    /// read, what was read (``readyResource(for:)``); the first request takes them. Holds one copy
    /// and tail from when the page is made until its document asks, about a second.
    private var ahead: (session: String, read: Task<(kept: JSONValue?, tail: JSONValue?), Never>)?
    private var read: (session: String, kept: JSONValue?, tail: JSONValue?)?
    /// The chats' lifecycle when the read ahead began: a sign-out since (``AgentPaneTailCache/clear()``)
    /// makes what it read no one's to serve.
    private var aheadGeneration: UInt64 = 0

    /// Whether the copy read ahead is still servable: no sign-out since it was read.
    private var aheadIsCurrent: Bool {
        aheadGeneration == AgentPaneTailCache.shared.generation && AgentPaneTailCache.shared.acceptsTails
    }

    /// The script at once, in the turn Chromium asks, once the read ahead is in (or when the page
    /// shows no chat, or one it may not keep): at launch the main thread runs a long queue, and the
    /// document's copy then waits on no task in it. Before the read is in, the request goes the usual way.
    func readyResource(for request: PageResourceRequest) -> PageResource? {
        guard request.prefix == AgentPaneChatSnapshots.prefix, request.path == ["chat.js"] else { return nil }
        let chat = session()
        let keeps = allowed() && !(chat?.isEmpty ?? true)
        let current = aheadIsCurrent
        guard !keeps || !current || read?.session == chat else { return nil }
        // After a sign-out the copy and tail read before it are dropped, and the page is answered with none.
        let kept = keeps && current ? read?.kept : nil
        let tail = keeps && current ? read?.tail : nil
        (ahead, read) = (nil, nil)
        return PageResource(data: AgentPaneTailCache.shared.snapshots.script(for: chat, allowed: allowed(), themeKey: themeKey(),
                                                                                 agentTheme: agentTheme(), kept: kept, tail: tail),
                            mimeType: "text/javascript")
    }

    /// Returns once the read ahead is in (a test waits on it).
    func readAhead() async { _ = await ahead?.read.value }

    func resource(for request: PageResourceRequest) async -> PageResource? {
        if request.prefix == PagePanelsConstants.bundlePrefix { return await appBundles?.resource(for: request) }
        guard request.prefix == AgentPaneChatSnapshots.prefix, request.path == ["chat.js"] else { return nil }
        let chat = session()
        let read = aheadIsCurrent ? ahead.flatMap { $0.session == chat ? $0.read : nil } : nil
        (ahead, self.read) = (nil, nil)
        return PageResource(data: await AgentPaneTailCache.shared.snapshots.script(for: chat, allowed: allowed(), themeKey: themeKey(),
                                                                                       agentTheme: agentTheme(), read: read),
                            mimeType: "text/javascript")
    }

    /// The copy answers whole (a script is never asked in ranges); media answers as it always has.
    func rangedResource(for request: PageResourceRequest, range: String?) async -> PageRangedResource? {
        if request.prefix == AgentPaneChatSnapshots.prefix {
            guard let script = await resource(for: request) else { return nil }
            // The script holds the chat's transcript: only the page's own document may run it, never
            // a cross-origin frame inside it (a localhost preview) loading it as a no-cors script.
            // The WebKit answer; Chromium's shim adds the same two headers to every cmux-page answer
            // (CEFShim cmux_page_path.h `PageResponseHeaders`), the ready one too.
            return PageRangedResource(status: 200, headers: ["Content-Type": "text/javascript", "Cache-Control": "no-store",
                                                             "Content-Length": String(script.data.count),
                                                             "Cross-Origin-Resource-Policy": "same-origin",
                                                             "X-Content-Type-Options": "nosniff"],
                                      data: script.data)
        }
        if request.prefix == MarkdownPageResource.library {
            // A chart's library answers whole, as the pane's own host serves it (`cmux-agent://pane/__lib/`).
            guard request.path.count == 1,
                  let data = await AgentPaneSchemeHandler.library(named: request.path[0], in: libraries) else { return nil }
            return PageRangedResource(status: 200, headers: ["Content-Type": "text/javascript; charset=utf-8",
                                                             "Content-Length": String(data.count),
                                                             "X-Content-Type-Options": "nosniff"],
                                      data: data)
        }
        if request.prefix == PagePanelsConstants.bundlePrefix {
            // An app section's image answers whole: images are small and never asked in ranges.
            guard let image = await appBundles?.resource(for: request) else { return nil }
            var headers = ["Content-Length": String(image.data.count), "Cache-Control": "no-store", "X-Content-Type-Options": "nosniff"]
            if let type = image.mimeType { headers["Content-Type"] = type }
            return PageRangedResource(status: 200, headers: headers, data: image.data)
        }
        return await AgentPageMediaResource.shared.rangedResource(for: request, range: range)
    }

    /// A local file's media range, read and answered off the main actor (``AgentPageMediaResource``).
    func detachedResource(for request: PageResourceRequest, range: String?) -> (@Sendable () async -> PageRangedResource?)? {
        AgentPageMediaResource.shared.detachedResource(for: request, range: range)
    }
}
