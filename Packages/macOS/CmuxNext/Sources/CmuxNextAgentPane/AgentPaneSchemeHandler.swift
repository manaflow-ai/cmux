import CmuxNextCompat
import CmuxNextPages
import Foundation
import UniformTypeIdentifiers
import WebKit

/// Serves the bundled agent pane under `cmux-agent://pane/`, so the page has
/// a real origin (`cmux-agent://pane`) instead of the `null` origin of a
/// `file://` page. acpmux's localhost listeners then allow exactly this
/// origin (plans/cmux-next/identity.md).
///
/// Only GET requests for files directly beside the page, and for the render
/// frame (`AgentPaneRenderFrame`), are answered; any other host, an escaping
/// path or a missing file fails the request.
/// Media the host granted the page (``AgentPaneMediaGrants``) is served from
/// `__media/` in byte ranges, and the chart library from `__lib/vega.js`.
final class AgentPaneSchemeHandler: NSObject, WKURLSchemeHandler {
    let root: URL
    /// The markdown viewer's bundled libraries (the chart library's files).
    let libraries: URL?

    init(root: URL, libraries: URL? = Bundle.main.resourceURL.map(PageDescriptor.markdownLibraries(inAppResources:))) {
        self.root = root.standardizedFileURL.resolvingSymlinksInPath()
        self.libraries = libraries
    }

    /// Tasks started and not yet answered or stopped; a stopped task must not be answered.
    var active: Set<ObjectIdentifier> = []

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        WebDevOverrideWatcher.shared.served(webView) // a web-dev.json change reloads it
        WebProjection.shared.served(webView, isDocument: task.request.mainDocumentURL == task.request.url) // a projection window's pane loads from its server
        if task.request.httpMethod.map({ $0 == "GET" }) ?? true,
           let url = task.request.url, AgentPaneRenderFrame.isFrame(url) {
            let data = AgentPaneRenderFrame.document
            let headers = AgentPaneRenderFrame.headers(length: data.count, artifact: AgentPaneRenderFrame.isArtifact(url))
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)
            task.didReceive(response ?? URLResponse(url: url, mimeType: "text/html", expectedContentLength: data.count, textEncodingName: "utf-8"))
            task.didReceive(data)
            task.didFinish()
            return
        }
        // The page's drawn-copy script (AgentPageResources on the page host): this host keeps none.
        if task.request.httpMethod.map({ $0 == "GET" }) ?? true, let url = task.request.url, url.path == "/\(AgentPaneChatSnapshots.prefix)/chat.js" {
            let data = Data("self.\(AgentPaneChatSnapshots.global)=null;".utf8)
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                           headerFields: Self.headers(for: URL(fileURLWithPath: "chat.js"), length: data.count))
            task.didReceive(response ?? URLResponse(url: url, mimeType: "text/javascript", expectedContentLength: data.count, textEncodingName: "utf-8"))
            task.didReceive(data)
            task.didFinish()
            return
        }
        if task.request.httpMethod.map({ $0 == "GET" }) ?? true, let url = task.request.url, let media = Self.mediaSource(for: url) {
            return serveMedia(media, url: url, task: task)
        }
        if task.request.httpMethod.map({ $0 == "GET" }) ?? true, let url = task.request.url, Self.isLibrary(url) {
            return serveLibrary(url: url, task: task)
        }
        if task.request.httpMethod.map({ $0 == "GET" }) ?? true, let url = task.request.url,
           let server = WebProjection.shared.override(for: webView).server, let remote = Self.devServerURL(for: url, server: server) {
            return serveDevServer(remote, server: server, url: url, task: task)
        }
        guard task.request.httpMethod.map({ $0 == "GET" }) ?? true,
              let url = task.request.url,
              let components = Self.pathComponents(for: url)
        else {
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let id = ObjectIdentifier(task)
        active.insert(id)
        WebBundleServedViews.shared.add(webView)
        let bundledRoot = root
        let initialRoot = servedRoot
        let live = initialRoot != bundledRoot
        // task-owner: one file read per scheme task; a stopped task is never answered
        Task { @MainActor [weak self] in
            // The web update this pane loaded with (WebBundleServedViews) serves its copy of the
            // same file, unless the web-dev.json overlay already serves this one.
            let served = live ? initialRoot : await WebBundleServedViews.shared.root(for: bundledRoot, in: webView)
            let isBundled = !live && served == bundledRoot
            let resolved = await Self.resolveAndRead(
                components: components,
                root: served,
                preCanonicalized: isBundled,
                fallbackRoot: (live || isBundled) ? nil : bundledRoot
            )
            guard let self, self.active.remove(id) != nil else { return }
            guard let (file, data) = resolved else {
                task.didFailWithError(URLError(.fileDoesNotExist))
                return
            }
            let response = HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: Self.headers(for: file, length: data.count)
            )
            task.didReceive(response ?? URLResponse(url: url, mimeType: nil, expectedContentLength: data.count, textEncodingName: nil))
            task.didReceive(data)
            task.didFinish()
        }
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        active.remove(ObjectIdentifier(task))
    }

    /// Reads `file` off the main thread.
    @concurrent nonisolated static func read(_ file: URL) async -> Data? {
        // concurrency-allow: @concurrent, so this read never runs on the main actor
        readSync(file)
    }

    private nonisolated static func readSync(_ file: URL) -> Data? {
        if let data = try? Data(blockingContentsOf: file, options: .mappedIfSafe) { return data }
        // The app stores the pane's lazy chunks packed (pack-webviews-chunks.py, CMUX-570).
        return PagePackedFile.read(file)
    }

    /// Resolves symlinks, checks the language pack, and reads `components` under `root` off the main actor.
    @concurrent nonisolated static func resolveAndRead(
        components: [String],
        root: URL,
        preCanonicalized: Bool = false,
        fallbackRoot: URL? = nil
    ) async -> (file: URL, data: Data)? {
        guard let file = resolveFile(components: components, root: root, preCanonicalized: preCanonicalized)
                ?? fallbackRoot.flatMap({ resolveFile(components: components, root: $0, preCanonicalized: true) }),
              let data = readSync(file)
        else { return nil }
        return (file, data)
    }

    /// Pure syntactic check of `url`: matching scheme/host and relative components with no `.` or `..`.
    nonisolated static func pathComponents(for url: URL) -> [String]? {
        guard url.scheme?.lowercased() == AgentPaneSource.bundledScheme,
              url.host?.lowercased() == AgentPaneSource.bundledHost
        else { return nil }
        let components = url.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !components.isEmpty, !components.contains(where: { $0 == ".." || $0 == "." }) else { return nil }
        return components
    }

    private nonisolated static func resolveFile(components: [String], root: URL, preCanonicalized: Bool) -> URL? {
        let base = preCanonicalized ? root : root.standardizedFileURL.resolvingSymlinksInPath()
        let file = components.reduce(base) { $0.appendingPathComponent($1) }.standardizedFileURL.resolvingSymlinksInPath()
        guard file.path.hasPrefix(base.path + "/") else { return nil }
        // A NIGHTLY ships the pane's string table in English only; the person's language comes in
        // the downloaded language pack (CMUX-570).
        return Bundle.languagePackFile(for: file) ?? file
    }

    /// The file `url` names inside `root`, or nil for another scheme or
    /// host, an empty path, or a path that leaves `root`.
    nonisolated static func fileURL(for url: URL, root: URL) -> URL? {
        guard let components = pathComponents(for: url) else { return nil }
        return resolveFile(components: components, root: root, preCanonicalized: false)
    }

    nonisolated static func mimeType(forExtension pathExtension: String) -> String {
        UTType(filenameExtension: pathExtension)?.preferredMIMEType ?? "application/octet-stream"
    }
}
