import CmuxNextPages
import Foundation

/// The agent page's granted video and audio on the shared page host (a remote chat's video read on
/// its machine, ``AgentPaneRemoteMedia``):
/// `cmux-page://cmux.agent/__media/<token>.<ext>`, the same files and the same byte ranges the old
/// pane host serves at `cmux-agent://pane/__media/` (``AgentPaneSchemeHandler/readSlice(of:range:)``),
/// so a player streams a file of any size. A token the host never granted is a 404. WebKit and
/// Chromium both ask in ranges (the page host passes the `Range` header); a whole-body request
/// gets a 404, never a whole file read.
@MainActor
final class AgentPageMediaResource: PageDynamicResourceSource, PageRangedResourceSource {
    static let shared = AgentPageMediaResource()
    static let prefix = "__media"

    func resource(for request: PageResourceRequest) async -> PageResource? { nil }

    func rangedResource(for request: PageResourceRequest, range: String?) async -> PageRangedResource? {
        guard let source = AgentPaneSchemeHandler.mediaSource(for: request.url),
              let slice = await AgentPaneSchemeHandler.readSlice(of: source, range: range) else { return nil }
        return PageRangedResource(status: slice.status, headers: slice.headers, data: slice.data)
    }

    /// A granted local file's range as a read that never returns to the main actor: the grant is
    /// looked up now, in the turn Chromium asks, and the read answers Chromium from its own task.
    /// A remote chat's media (read through its transport) goes the usual way.
    func detachedResource(for request: PageResourceRequest, range: String?) -> (@Sendable () async -> PageRangedResource?)? {
        guard request.prefix == Self.prefix, let source = AgentPaneSchemeHandler.mediaSource(for: request.url) else { return nil }
        let file: URL, gate: Task<Bool, Never>?
        switch source {
        case .file(let url): (file, gate) = (url, nil)
        case .checked(let url, let check): (file, gate) = (url, check)
        case .remote: return nil
        }
        return {
            if let gate, !(await gate.value) { return nil }
            guard let slice = await AgentPaneSchemeHandler.readSlice(of: file, range: range) else { return nil }
            return PageRangedResource(status: slice.status, headers: slice.headers, data: slice.data)
        }
    }
}
