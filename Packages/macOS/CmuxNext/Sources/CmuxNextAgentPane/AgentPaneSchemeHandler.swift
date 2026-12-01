import CmuxNextPages
import Foundation
import UniformTypeIdentifiers
import WebKit

/// Serves the engine's web client under `cmux-agent://engine/` (AgentPaneSource+Engine.swift),
/// so the page has a real origin instead of the `null` origin of a `file://` page.
///
/// Only GET requests for the client's files (or `index.html` for a client route) are answered;
/// any other host, an escaping path or a missing file fails the request.
final class AgentPaneSchemeHandler: NSObject, WKURLSchemeHandler {
    let root: URL

    init(root: URL) {
        self.root = root.standardizedFileURL.resolvingSymlinksInPath()
    }

    /// Tasks started and not yet answered or stopped; a stopped task must not be answered.
    var active: Set<ObjectIdentifier> = []

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        serveEngine(task)
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        active.remove(ObjectIdentifier(task))
    }

    /// One engine client file (GET only), or `index.html` for a client route, with the engine policy.
    private func serveEngine(_ task: any WKURLSchemeTask) {
        guard task.request.httpMethod.map({ $0 == "GET" }) ?? true, let url = task.request.url,
              let file = AgentPaneSource.engineFileURL(for: url, root: root)
        else {
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let id = ObjectIdentifier(task)
        active.insert(id)
        // task-owner: one file read per scheme task; a stopped task is never answered
        Task { @MainActor [weak self] in
            let data = await Self.read(file)
            guard let self, self.active.remove(id) != nil else { return }
            guard let data else { return task.didFailWithError(URLError(.fileDoesNotExist)) }
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                           headerFields: AgentPaneSource.engineHeaders(for: file, length: data.count))
            task.didReceive(response ?? URLResponse(url: url, mimeType: nil, expectedContentLength: data.count, textEncodingName: nil))
            task.didReceive(data)
            task.didFinish()
        }
    }

    /// Reads `file` off the main thread.
    @concurrent nonisolated static func read(_ file: URL) async -> Data? {
        // concurrency-allow: @concurrent, so this read never runs on the main actor
        if let data = try? Data(contentsOf: file, options: .mappedIfSafe) { return data }
        // The app stores the pane's lazy chunks packed (pack-webviews-chunks.py, CMUX-570).
        return PagePackedFile.read(file)
    }

    nonisolated static func mimeType(forExtension pathExtension: String) -> String {
        UTType(filenameExtension: pathExtension)?.preferredMIMEType ?? "application/octet-stream"
    }
}
