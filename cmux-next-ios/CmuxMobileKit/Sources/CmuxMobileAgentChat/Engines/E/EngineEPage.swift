#if os(iOS)
import Foundation
import UniformTypeIdentifiers
import WebKit

/// The Mac's agent chat page (webviews `agent-session/acpmux`, built by
/// `scripts/cmux-next/build-agent-pane-web.sh`) as this app ships it: the `agent-pane` folder in the app's
/// own bundle, copied there at build time (`cmux-next-ios/scripts/engine-e-web-bundle.sh`). The page is
/// never loaded from a server: it is served to its web view from this folder only.
enum EngineEPage {
    /// The bundled page's folder, or nil in a build that has none (engine E then falls back to the
    /// current engine).
    static let root: URL? = {
        guard let url = Bundle.main.url(forResource: "agent-pane", withExtension: nil) else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.appendingPathComponent("index.html").path, isDirectory: &isDirectory),
              !isDirectory.boolValue else { return nil }
        return url.standardizedFileURL.resolvingSymlinksInPath()
    }()

    /// The page's scheme and host, as the Mac serves it (`cmux-agent://pane/`): a real origin, which the
    /// page's policy (`script-src 'self'`) needs.
    static let scheme = "cmux-agent"
    static let host = "pane"
    static let indexURL = URL(string: "cmux-agent://pane/index.html")!
}

/// Serves the bundled page under `cmux-agent://pane/`: GET requests for files inside the page's folder
/// only (an escaping path, another host or a missing file fails the request), and the stub of the Mac's
/// drawn-copy script (`__snapshot/chat.js`), which this host keeps none of.
final class EngineESchemeHandler: NSObject, WKURLSchemeHandler {
    let root: URL
    /// Tasks started and not yet answered or stopped; a stopped task must not be answered.
    private var active: Set<ObjectIdentifier> = []

    init(root: URL) {
        self.root = root
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard task.request.httpMethod.map({ $0 == "GET" }) ?? true, let url = task.request.url else {
            task.didFailWithError(URLError(.unsupportedURL))
            return
        }
        if url.path == "/__snapshot/chat.js" {
            answer(task, url: url, data: Data("self.__cmuxChatSnapshot=null;".utf8), type: "text/javascript")
            return
        }
        guard let file = Self.fileURL(for: url, root: root) else {
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let id = ObjectIdentifier(task)
        active.insert(id)
        Task { @MainActor [weak self] in
            let data = await Self.read(file)
            guard let self, self.active.remove(id) != nil else { return }
            guard let data else {
                task.didFailWithError(URLError(.fileDoesNotExist))
                return
            }
            self.answer(task, url: url, data: data, type: Self.mimeType(file.pathExtension), policy: file.pathExtension.lowercased() != "html")
        }
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        active.remove(ObjectIdentifier(task))
    }

    private func answer(_ task: any WKURLSchemeTask, url: URL, data: Data, type: String, policy: Bool = true) {
        var headers = [
            "Content-Type": type,
            "Content-Length": String(data.count),
            "Cache-Control": "no-store",
            "X-Content-Type-Options": "nosniff",
        ]
        // A worker takes its policy from its own response (the page's meta tag covers the document):
        // it may open no connection and load nothing (the Mac's `resourcePolicy`).
        if policy { headers["Content-Security-Policy"] = "default-src 'none'" }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)
        task.didReceive(response ?? URLResponse(url: url, mimeType: type, expectedContentLength: data.count, textEncodingName: nil))
        task.didReceive(data)
        task.didFinish()
    }

    /// Reads `file` off the main thread.
    @concurrent nonisolated static func read(_ file: URL) async -> Data? {
        try? Data(contentsOf: file, options: .mappedIfSafe)
    }

    /// The file `url` names inside `root`, or nil for another scheme or host, an empty path, or a path
    /// that leaves `root`.
    nonisolated static func fileURL(for url: URL, root: URL) -> URL? {
        guard url.scheme?.lowercased() == EngineEPage.scheme, url.host?.lowercased() == EngineEPage.host else { return nil }
        let components = url.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !components.isEmpty, !components.contains(where: { $0 == ".." || $0 == "." }) else { return nil }
        let file = components.reduce(root) { $0.appendingPathComponent($1) }.standardizedFileURL.resolvingSymlinksInPath()
        guard file.path.hasPrefix(root.path + "/") else { return nil }
        return file
    }

    nonisolated static func mimeType(_ pathExtension: String) -> String {
        switch pathExtension.lowercased() {
        case "js", "mjs": "text/javascript"
        case "html": "text/html"
        case "css": "text/css"
        case "json": "application/json"
        case "wasm": "application/wasm"
        default: UTType(filenameExtension: pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        }
    }
}
#endif
