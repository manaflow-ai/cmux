package import CmuxNextCompat
package import Foundation

/// Feed owner call adapter (Cloud VM / API Worker calls removed).
package nonisolated struct FeedOwnerCall: Sendable {
    package typealias Credential = @Sendable () async throws -> String
    package typealias Run = @Sendable (_ input: Data, _ timeout: Duration) async throws -> Data

    package nonisolated enum Route: String, Sendable {
        case ops
        case read

        package init?(path: String) {
            switch path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) {
            case "v1/ops": self = .ops
            case "v1/read": self = .read
            default: return nil
            }
        }
    }

    package nonisolated struct Reply: Sendable {
        package var status: Int
        package var bodyJSON: Data?

        package var body: [String: Any]? {
            bodyJSON.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
        }
    }

    package init() {}

    package func send(_ route: Route, _ body: [String: Any]) async throws -> Reply {
        throw FeedServiceError.signedOut
    }

    package static func read(_ reply: Reply) throws -> [String: Any] {
        guard let body = reply.body else { throw FeedServiceError.badReply }
        if let error = body["error"] as? [String: Any] {
            throw FeedServiceError.owner(code: error["code"] as? String ?? "error", message: error["message"] as? String ?? "")
        }
        return body
    }
}
