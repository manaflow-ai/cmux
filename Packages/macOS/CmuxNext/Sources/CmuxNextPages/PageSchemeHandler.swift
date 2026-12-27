import Foundation
import CmuxNextCompat
import UniformTypeIdentifiers
import WebKit
import CmuxNextFirstPartyPages

/// Serves bundled pages under `cmux-page://<page id>/` (one origin per page). Only GET requests
/// for files inside the page's own resource directory are answered; another host, an escaping
/// path or a missing file fails the request. `/` is the page's `index.html`. Every response
/// carries the page's CSP (``PageDescriptor/csp``, strict unless a first-party page widens it)
/// and `nosniff`.
///
/// A path whose first component is one of the descriptor's ``PageDescriptor/dynamicPrefixes``
/// goes to the page instance's ``PageDynamicResourceSource`` first and only: its answer, or a
/// 404 with the same headers. The same containment rules apply (no `.` or `..` components).
///
/// Absorbed from the Settings lead's `SettingsPageSchemeHandler` (branch
/// feat-cmux-next-settings-react), generalized to every page.
final class PageSchemeHandler: NSObject, WKURLSchemeHandler {

    /// Where a request goes.
    nonisolated enum Route: Equatable {
        case artifact
        case file(URL)
        case dynamic(PageResourceRequest)
    }

    /// What a request is answered with: a response and its body, or nil to fail the task.
    nonisolated struct Reply {
        let response: HTTPURLResponse
        let body: Data
    }

    struct Served {
        let page: PageDescriptor
        let root: URL
        weak var dynamicSource: (any PageDynamicResourceSource)?
    }

    private let resolve: (String) -> Served?
    /// The Vite server pages load from (``PageDevServer``, Debug only), nil for the bundled pages.
    let devServer: PageDevServer?
    /// Fetches one file from ``devServer`` (tests replace it).
    var fetchDevServer: @Sendable (URLRequest) async -> (Data, HTTPURLResponse)? = { await PageDevServer.fetch($0) }
    /// The live override (``WebDevOverride/current``; tests replace it).
    var liveOverride: @Sendable () -> WebDevOverride = { WebDevOverride.current }
    /// The projection windows (``WebProjection/shared``; tests replace it).
    var projection = WebProjection.shared
    /// The web-update overlay and per-view pinning tables (tests replace them).
    var overlay = WebBundleOverlay.shared
    var servedViews = WebBundleServedViews.shared
    /// The bundled `agent-pane` folder for shared Settings chat fonts (tests replace it).
    var bundledAgentPaneRoot: () -> URL? = { Bundle.main.resourceURL.map(PageDescriptor.agentPaneResources(inAppResources:)) }
    /// Update-scoped cache of decoded chat font bytes for this handler.
    private let chatFontCache = ChatFontChunkCache()
    /// Tasks started and not yet answered or stopped; a stopped task must not be answered.
    private var active: Set<ObjectIdentifier> = []

    init(page: PageDescriptor, root: URL, dynamicSource: (any PageDynamicResourceSource)? = nil,
         devServer: PageDevServer? = PageDevServer.current) {
        self.devServer = devServer
        let served = Served(page: page, root: root.standardizedFileURL.resolvingSymlinksInPath(), dynamicSource: dynamicSource)
        let host = page.id.lowercased()
        resolve = { $0 == host ? served : nil }
    }

    /// Creates a handler whose page origin resolves to one of the supplied bundled pages.
    init(resolve: @escaping (String) -> Served?, devServer: PageDevServer? = PageDevServer.current) {
        self.resolve = resolve
        self.devServer = devServer
    }

    private func served(_ url: URL) -> Served? {
        guard url.scheme?.lowercased() == PageDescriptor.scheme,
              let host = url.host?.lowercased() else { return nil }
        if let served = resolve(host) { return served }
        // The Artifacts pane reuses the exact agent bootstrap. No other cross-origin
        // path (including query/fragment variants) is resolved through its bundle.
        guard PageArtifactFrame.isFrame(url), let served = resolve("cmux.artifacts"),
              served.page.id.lowercased() == "cmux.artifacts" else { return nil }
        return served
    }

    /// The page's directory inside this module's resource bundle (`Resources/pages/<resource>`).
    static func bundledRoot(for page: PageDescriptor) -> URL? {
        Bundle.module.url(forResource: page.resource, withExtension: nil, subdirectory: "pages")
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        WebDevOverrideWatcher.shared.served(webView) // a web-dev.json change reloads it
        projection.served(webView, isDocument: task.request.mainDocumentURL == task.request.url) // a projection window's pages load from its server
        let request = task.request
        guard request.httpMethod.map({ $0 == "GET" }) ?? true,
              let url = request.url, let served = served(url),
              Self.route(for: url, page: served.page, root: served.root) != nil
        else {
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let id = ObjectIdentifier(task)
        active.insert(id)
        WebBundleServedViews.shared.add(webView)
        let range = request.value(forHTTPHeaderField: "Range")
        // task-owner: one file read or dynamic lookup per scheme task; a stopped task is never answered
        Task { @MainActor [weak self] in
            guard let self else { return }
            let reply = await self.reply(to: url, range: range, webView: webView)
            guard self.active.remove(id) != nil else { return }
            guard let reply else {
                task.didFailWithError(URLError(.fileDoesNotExist))
                return
            }
            task.didReceive(reply.response)
            if !reply.body.isEmpty { task.didReceive(reply.body) }
            task.didFinish()
        }
    }

    /// The reply for a GET of `url`: a bundled file (nil when missing or outside the root, as
    /// before), or the dynamic source's answer (a 404 when it has none). With a ``devServer`` a
    /// page file comes from that server instead. The live override (``WebDevOverride``) is read
    /// per request: its server's answers, else (a stopped server, a 4xx or 5xx) its overlay
    /// folder's file, else, with an active web update (``WebBundleOverlay``), the update's copy
    /// of the page's folder, else the bundled one. A view in a projection window (``WebProjection``)
    /// reads that window's server in place of the override's. `range` is the request's `Range` header, which
    /// only a ranged dynamic source (``PageRangedResourceSource``) reads. `webView`'s request reads
    /// the update that page loaded with (``WebBundleServedViews``), any other the active one.
    func reply(to url: URL, range: String? = nil, webView: WKWebView? = nil) async -> Reply? {
        guard let served = served(url) else { return nil }
        if PageArtifactFrame.parentIDs.contains(served.page.id.lowercased()), PageArtifactFrame.isFrame(url) {
            return Self.artifactReply(url: url)
        }
        var live = liveOverride()
        // A projection window's server wins over the launch variable's too (``WebProjection``).
        let projected = projection.server(for: webView)
        if let projected { live.server = projected }
        let launchServer = projected == nil ? devServer : nil
        if let devServer = launchServer ?? live.server, let remote = devServer.url(for: url, page: served.page) {
            let request = devServer.request(for: remote)
            // The document must be HTML, or the page falls back to its bundled one (or, for the launch
            // variable, fails): an answer drawn as text shows the page's source.
            let document = PageDevServer.isDocument(url, page: served.page)
            if let (body, response) = await fetchDevServer(request), devServer.answered(response, to: request),
               launchServer != nil || response.statusCode < 400,
               !document || PageDevServer.isHTML(response.value(forHTTPHeaderField: "Content-Type")) {
                let type = response.value(forHTTPHeaderField: "Content-Type").flatMap(Self.validMIMEType)
                    ?? Self.mimeType(forExtension: remote.pathExtension)
                return Self.reply(url: url, csp: devServer.csp(for: served.page), status: response.statusCode, mimeType: type, body: body)
            }
            // The launch variable's server (Debug) fails the request, as before.
            if launchServer != nil { return nil }
        }
        let update = if let webView {
            await servedViews.root(for: served.root, in: webView, overlay: overlay)
        } else {
            await overlay.root(for: served.root)
        }
        let root = live.overlayRoot(for: served.page, bundledRoot: served.root) ?? update
        switch Self.route(for: url, page: served.page, root: root) {
        case nil:
            return nil
        case .artifact:
            return Self.artifactReply(url: url)
        case .file(let file):
            guard let data = await Self.read(file) else { return nil }
            return Self.reply(url: url, page: served.page, status: 200, mimeType: Self.mimeType(forExtension: file.pathExtension), body: data)
        case .dynamic(let request):
            if request.prefix == ChatFontChunkReader.prefix, served.page.id.lowercased() == PageDescriptor.settings.id {
                let answer = await chatFontResponse(for: request, live: live, webView: webView)
                return Self.reply(url: url, page: served.page, status: answer.status, mimeType: answer.mimeType, body: answer.body)
            }
            if let ranged = served.dynamicSource as? any PageRangedResourceSource {
                return await Self.rangedReply(url: url, page: served.page, request: request, range: range, source: ranged)
            }
            let answer = await Self.dynamicResponse(to: request, source: served.dynamicSource)
            return Self.reply(url: url, page: served.page, status: answer.status, mimeType: answer.mimeType, body: answer.body)
        }
    }

    /// Serves Settings' `chat-font/<Name>.woff2` from the agent-pane chunks folder of the same
    /// pinned web update that `webView` loaded with (or the active update when unpinned).
    func chatFontResponse(for request: PageResourceRequest, live: WebDevOverride, webView: WKWebView?) async -> PageChromiumResponse {
        guard request.path.count == 1, let name = request.path[0].removingPercentEncoding,
              let bundled = bundledAgentPaneRoot() else { return .notFound }
        let update = if let webView {
            await servedViews.root(for: bundled, in: webView, overlay: overlay)
        } else {
            await overlay.root(for: bundled)
        }
        let resolved = live.overlayRoot("agent-pane") ?? update
        let chunksDir = resolved.appendingPathComponent("chunks", isDirectory: true)
        guard let data = await chatFontCache.font(named: name, in: chunksDir) else { return .notFound }
        return PageChromiumResponse(status: 200, mimeType: "font/woff2", body: data)
    }

    /// A Chromium page's file while the live web loop runs: ``reply(to:range:webView:)`` for a
    /// handler of `page` at `root`, as Chromium takes it, with that reply's CSP. A 404 when there is
    /// no root or no reply.
    /// `pinnedIn`: the host view of the Chromium page asking, whose requests read the update its
    /// document loaded with (``WebBundleServedViews/chromiumDocument(_:)``); nil reads the active one.
    static func liveChromiumResponse(to url: URL, range: String?, page: PageDescriptor, root: URL?,
                                     dynamicSource: (any PageDynamicResourceSource)?,
                                     pinnedIn webView: WKWebView? = nil) async -> PageChromiumResponse {
        guard let root else { return .notFound }
        let handler = PageSchemeHandler(page: page, root: root, dynamicSource: dynamicSource)
        if let webView, PageDevServer.isDocument(url, page: page) { WebBundleServedViews.shared.chromiumDocument(webView) }
        guard let reply = await handler.reply(to: url, range: range, webView: webView) else { return .notFound }
        return chromiumResponse(reply)
    }

    /// `reply` as Chromium takes it: status, type, body, the byte-range headers and the CSP.
    nonisolated static func chromiumResponse(_ reply: Reply) -> PageChromiumResponse {
        let response = reply.response
        var range: [String: String] = [:]
        for name in ["Content-Range", "Accept-Ranges"] {
            if let value = response.value(forHTTPHeaderField: name) { range[name] = value }
        }
        let type = response.value(forHTTPHeaderField: "Content-Type").flatMap(validMIMEType)
            ?? response.mimeType ?? "application/octet-stream"
        return PageChromiumResponse(status: response.statusCode, mimeType: type, body: reply.body, rangeHeaders: range,
                                    csp: response.value(forHTTPHeaderField: "Content-Security-Policy"))
    }

    /// The answer to a request under a dynamic prefix, in either engine: the source's resource with
    /// its type (a malformed or missing type falls back to the name's extension), else a 404.
    static func dynamicResponse(to request: PageResourceRequest,
                                source: (any PageDynamicResourceSource)?) async -> PageChromiumResponse {
        guard let resource = await source?.resource(for: request) else { return .notFound }
        let fallback = mimeType(forExtension: request.path.last.map { ($0 as NSString).pathExtension } ?? "")
        let type = resource.mimeType.flatMap(validMIMEType) ?? fallback
        return PageChromiumResponse(status: 200, mimeType: type, body: resource.data)
    }

    /// The source's answer at once (``PageReadyResourceSource``), as ``dynamicResponse(to:source:)``
    /// gives it; nil when it has none ready.
    static func readyResponse(to request: PageResourceRequest, source: any PageReadyResourceSource) -> PageChromiumResponse? {
        guard let resource = source.readyResource(for: request) else { return nil }
        let fallback = mimeType(forExtension: request.path.last.map { ($0 as NSString).pathExtension } ?? "")
        return PageChromiumResponse(status: 200, mimeType: resource.mimeType.flatMap(validMIMEType) ?? fallback, body: resource.data)
    }

    /// A ranged source's answer as it set it (206 and `Content-Range` for a range), else a 404 with
    /// the page's headers.
    static func rangedReply(url: URL, page: PageDescriptor, request: PageResourceRequest, range: String?,
                            source: any PageRangedResourceSource) async -> Reply {
        guard let resource = await source.rangedResource(for: request, range: range),
              let response = HTTPURLResponse(url: url, statusCode: resource.status, httpVersion: "HTTP/1.1",
                                             headerFields: resource.headers)
        else { return reply(url: url, page: page, status: 404, mimeType: "text/plain", body: Data()) }
        return Reply(response: response, body: resource.data)
    }

    /// A ranged source's byte range as Chromium takes it: the status, the type, the bytes and the
    /// `Content-Range` and `Accept-Ranges` the source set; a 404 when it has none. Chromium adds the
    /// page's CSP and the other page headers itself.
    static func rangedResponse(to request: PageResourceRequest, range: String?,
                               source: any PageRangedResourceSource) async -> PageChromiumResponse {
        guard let resource = await source.rangedResource(for: request, range: range) else { return .notFound }
        return chromiumResponse(resource)
    }

    /// The source's off-main read for `request` (``PageDetachedResourceSource``), as
    /// ``rangedResponse(to:range:source:)`` answers it; nil when the source does not take it.
    static func detachedResponse(to request: PageResourceRequest, range: String?,
                                 source: any PageDetachedResourceSource) -> (@Sendable () async -> PageChromiumResponse)? {
        guard let read = source.detachedResource(for: request, range: range) else { return nil }
        return { await read().map(chromiumResponse) ?? .notFound }
    }

    /// A ranged answer as Chromium takes it: its type, status, body and range headers.
    nonisolated static func chromiumResponse(_ resource: PageRangedResource) -> PageChromiumResponse {
        let type = resource.headers["Content-Type"].flatMap(validMIMEType) ?? "application/octet-stream"
        let kept = resource.headers.filter { $0.key == "Content-Range" || $0.key == "Accept-Ranges" }
        return PageChromiumResponse(status: resource.status, mimeType: type, body: resource.data, rangeHeaders: kept)
    }

    /// The dynamic request `url` makes of `page`, nil when it is not under one of the page's dynamic
    /// prefixes (another origin, a static file, a `.` or `..` component).
    nonisolated static func dynamicRequest(for url: URL, page: PageDescriptor) -> PageResourceRequest? {
        guard case .dynamic(let request)? = route(for: url, page: page, root: URL(fileURLWithPath: "/", isDirectory: true)) else {
            return nil
        }
        return request
    }

    /// A response with the headers every page response carries.
    nonisolated static func reply(url: URL, page: PageDescriptor, status: Int, mimeType: String, body: Data) -> Reply {
        reply(url: url, csp: page.csp, status: status, mimeType: mimeType, body: body)
    }

    /// A response with `csp` and the other headers every page response carries.
    nonisolated static func reply(url: URL, csp: PageCSP, status: Int, mimeType: String, body: Data) -> Reply {
        reply(url: url, cspHeader: csp.header, status: status, mimeType: mimeType, body: body)
    }

    nonisolated static func artifactReply(url: URL) -> Reply {
        let body = PageArtifactFrame.document
        let headers = [
            "Content-Type": "text/html; charset=utf-8", "Content-Length": String(body.count), "Cache-Control": "no-store",
            "Content-Security-Policy": PageArtifactFrame.csp, "Permissions-Policy": PageArtifactFrame.permissionsPolicy,
            "X-Content-Type-Options": "nosniff", "Referrer-Policy": "no-referrer",
        ]
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)
            ?? HTTPURLResponse(url: url, mimeType: "text/html", expectedContentLength: body.count, textEncodingName: "utf-8")
        return Reply(response: response, body: body)
    }

    nonisolated static func reply(url: URL, cspHeader: String, status: Int, mimeType: String, body: Data) -> Reply {
        let headers = [
            "Content-Type": mimeType, "Content-Length": String(body.count), "Cache-Control": "no-store",
            "Content-Security-Policy": cspHeader, "X-Content-Type-Options": "nosniff",
        ]
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)
            ?? HTTPURLResponse(url: url, mimeType: mimeType, expectedContentLength: body.count, textEncodingName: nil)
        return Reply(response: response, body: body)
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        active.remove(ObjectIdentifier(task))
    }

    @concurrent nonisolated static func read(_ file: URL) async -> Data? {
        // concurrency-allow: @concurrent, so this read never runs on the main actor
        if let data = try? Data(contentsOf: file, options: .mappedIfSafe) { return data }
        // A page the first window never shows ships packed (PagePackedFile, CMUX-570).
        return PagePackedFile.read(file)
    }

    /// Where `url` goes: a dynamic prefix of the page, else the file it names inside `root`. Nil
    /// for another scheme or page, a path with `.` or `..` components, or a path that leaves
    /// `root`. An empty path is the page's ``PageDescriptor/entry``.
    nonisolated static func route(for url: URL, page: PageDescriptor, root: URL) -> Route? {
        if PageArtifactFrame.isArtifactURL(url) {
            return PageArtifactFrame.parentIDs.contains(page.id.lowercased()) && PageArtifactFrame.isFrame(url) ? .artifact : nil
        }
        guard page.owns(url) else { return nil }
        var components = url.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        if components.isEmpty { components = page.entry.split(separator: "/").map(String.init) }
        guard !components.contains(where: { $0 == ".." || $0 == "." }) else { return nil }
        if let prefix = components.first, page.dynamicPrefixes.contains(prefix) {
            return .dynamic(PageResourceRequest(prefix: prefix, path: Array(components.dropFirst()), url: url))
        }
        // Build-owned shared assets for the first-party pages. Keep the page's origin and CSP;
        // only this sibling asset directory is mounted, never another page's resources. JavaScript
        // chunks and the shared stylesheet are the only formats this mount exposes.
        // `root` is already the page's pinned bundle/update/overlay, so chunks follow that tree.
        if components.first == "__shared", FirstPartyPages.shippedIDs.contains(page.id.lowercased()),
           root.lastPathComponent == page.resource, root.deletingLastPathComponent().lastPathComponent == "pages" {
            guard components.count == 2, ["js", "css"].contains((components[1] as NSString).pathExtension.lowercased()) else { return nil }
            let shared = root.standardizedFileURL.resolvingSymlinksInPath().deletingLastPathComponent()
                .appendingPathComponent("__shared", isDirectory: true)
            guard shared.standardizedFileURL == shared.standardizedFileURL.resolvingSymlinksInPath() else { return nil }
            return fileURL(components: Array(components.dropFirst()), root: shared).map(Route.file)
        }
        return fileURL(components: components, root: root).map(Route.file)
    }

    /// The file `url` names inside `root`, or nil (see ``route(for:page:root:)``). A path under
    /// a dynamic prefix is never a file.
    nonisolated static func fileURL(for url: URL, page: PageDescriptor, root: URL) -> URL? {
        guard case .file(let file) = route(for: url, page: page, root: root) else { return nil }
        return file
    }

    private nonisolated static func fileURL(components: [String], root: URL) -> URL? {
        let base = root.standardizedFileURL.resolvingSymlinksInPath()
        let file = components.reduce(base) { $0.appendingPathComponent($1) }.standardizedFileURL.resolvingSymlinksInPath()
        guard file.path.hasPrefix(base.path + "/") else { return nil }
        // A NIGHTLY ships a page's string table in English only; the person's language comes in
        // the downloaded language pack (CMUX-570).
        return Bundle.languagePackFile(for: file) ?? file
    }

    private nonisolated static let mimeTypeRegex = try? NSRegularExpression(
        pattern: #"^[A-Za-z0-9!#$&^_.+-]+/[A-Za-z0-9!#$&^_.+-]+(; ?charset=[A-Za-z0-9_.-]+)?$"#
    )

    /// `type` when it is a plain `type/subtype` with an optional `charset` (no header injection),
    /// else nil.
    nonisolated static func validMIMEType(_ type: String) -> String? {
        mimeTypeRegex?.firstMatch(in: type, range: NSRange(type.startIndex..., in: type)) != nil ? type : nil
    }

    nonisolated static func mimeType(forExtension pathExtension: String) -> String {
        let ext = pathExtension.lowercased()
        // Module scripts need a JavaScript type, and UTType does not know every extension (.mjs).
        switch ext {
        case "js", "mjs": return "text/javascript"
        case "css": return "text/css"
        case "html", "htm": return "text/html"
        case "json": return "application/json"
        case "wasm": return "application/wasm"
        case "svg": return "image/svg+xml"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "webp": return "image/webp"
        case "gif": return "image/gif"
        case "ico": return "image/vnd.microsoft.icon"
        case "woff2": return "font/woff2"
        case "ttf": return "font/ttf"
        case "otf": return "font/otf"
        case "txt": return "text/plain"
        case "pdf": return "application/pdf"
        case "": return "application/octet-stream"
        default: break
        }
        return UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
    }
}
