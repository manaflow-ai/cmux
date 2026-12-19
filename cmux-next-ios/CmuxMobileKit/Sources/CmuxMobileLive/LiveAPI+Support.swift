import Foundation

/// The in-app support chat's endpoints (`/v1/support/*`). Raw bytes out: the chat's own types and
/// decoding live with the chat (CmuxMobileAgentChat `SupportChatClient`, adapted in CmuxMobileShell).
extension LiveAPI {
    /// `GET /v1/support/thread?after=<id>`.
    public func supportThread(after: String?) async throws -> Data {
        try await call("GET", "v1/support/thread", query: after.map { [URLQueryItem(name: "after", value: $0)] } ?? [])
    }

    /// `POST /v1/support/messages` with `{"clientId","body","attachments":[{"name","mime","dataBase64"}]}`.
    /// A minute to answer: the body carries the attachments.
    public func postSupportMessage(_ body: [String: Any]) async throws -> Data {
        try await call("POST", "v1/support/messages", body: body, timeout: 60)
    }

    /// `GET /v1/support/attachments/:id`: the attachment's bytes.
    public func supportAttachment(id: String) async throws -> Data {
        try await call("GET", "v1/support/attachments/\(id)", timeout: 60)
    }

    /// Whether a failure is the service's `404 {"error":"support_disabled"}`.
    public static func isSupportDisabled(_ error: any Error) -> Bool {
        guard let failure = error as? Failure, failure.status == 404 else { return false }
        return failure.code == "support_disabled" || failure.message.contains("support_disabled")
    }
}
