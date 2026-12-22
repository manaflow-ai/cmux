import CmuxEgress
public import Foundation

/// Authentication context attached to every `/v1/collab` HTTP and WebSocket request.
public nonisolated struct CollabAuthContext: Sendable, Equatable {
    /// Existing cmux bearer session token (`Authorization: Bearer <token>`).
    public var bearerToken: String
    /// Optional selected team identifier forwarded via `x-cmux-team` when present.
    public var teamID: String?

    /// Creates an auth context.
    public init(bearerToken: String, teamID: String? = nil) {
        self.bearerToken = bearerToken
        self.teamID = teamID
    }
}

/// Transport abstraction for `/v1/collab` HTTP calls, injectable for unit and integration tests.
public nonisolated protocol CollabHTTPTransport: Sendable {
    /// Executes an HTTP request and returns its status code and raw response body.
    func send(_ request: URLRequest) async throws -> (status: Int, data: Data)
}

/// Live `URLSession` transport routed through `CmuxEgress` so every host obeys `docs/privacy.md`.
public nonisolated final class URLSessionCollabHTTPTransport: CollabHTTPTransport {
    private let session: URLSession

    /// Creates a gated ephemeral HTTP session for `/v1/collab`.
    public init(timeout: TimeInterval = 20) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForRequest = timeout
        session = CmuxEgress.session(site: "CmuxNextCollab.HTTP", configuration: configuration)
    }

    /// Sends `request` over the egress-gated `URLSession`.
    public func send(_ request: URLRequest) async throws -> (status: Int, data: Data) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw CollabError.transport("Non-HTTP response from /v1/collab.")
        }
        return (http.statusCode, data)
    }
}
