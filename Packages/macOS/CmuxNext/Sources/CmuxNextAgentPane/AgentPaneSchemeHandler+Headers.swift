import Foundation

extension AgentPaneSchemeHandler {
    /// The policy every file but a page document is served with, unless the caller sets its own
    /// (the engine client's files take ``AgentPaneSource/enginePolicy``). A worker takes its
    /// policy from its own response, so this keeps it from opening any connection or loading
    /// anything.
    nonisolated static let resourcePolicy = "default-src 'none'"

    /// The response headers for `file`, `length` bytes long.
    nonisolated static func headers(for file: URL, length: Int) -> [String: String] {
        let ext = file.pathExtension.lowercased()
        var headers = [
            "Content-Type": ext == "js" || ext == "mjs" ? "text/javascript" : ext == "html" ? "text/html" : mimeType(forExtension: ext),
            "Content-Length": String(length),
            "Cache-Control": "no-store",
            "X-Content-Type-Options": "nosniff",
        ]
        if ext != "html" { headers["Content-Security-Policy"] = resourcePolicy }
        return headers
    }
}
