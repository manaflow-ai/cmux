import Foundation

/// Why the token server rejected a refresh token.
///
/// A rejection is the only refresh outcome that clears the stored session, so
/// it carries the evidence a host app needs to log a named cause for that
/// clear. It holds no token material.
public struct StackAuthRefreshRejection: Sendable, Equatable {
    /// The HTTP status of the rejection (400 or 401).
    public let statusCode: Int
    /// The server's error code: the Stack known-error code when present, else
    /// the OAuth `error` field (for example `invalid_grant`), else `unknown`.
    public let reason: String

    public init(statusCode: Int, reason: String) {
        self.statusCode = statusCode
        self.reason = reason
    }

    /// Classifies a 400/401 answer from the token endpoint.
    ///
    /// Returns `nil` when the body is not JSON: such an answer came from a
    /// proxy, captive portal or edge, not the token server, and must not
    /// clear the session.
    static func classify(statusCode: Int, contentType: String?, knownErrorHeader: String?, data: Data) -> StackAuthRefreshRejection? {
        guard StackAuthRateLimitReporting.bodyKind(contentType: contentType, data: data) == .json,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let candidates: [String?] = [
            knownErrorHeader,
            object["code"] as? String,
            object["error"] as? String,
        ]
        let reason = candidates.lazy
            .compactMap { $0.map(sanitizedCode) }
            .first { !$0.isEmpty } ?? "unknown"
        return StackAuthRefreshRejection(statusCode: statusCode, reason: reason)
    }

    /// Keeps a server code log-safe: identifier characters only, bounded.
    private static func sanitizedCode(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-."))
        return String(String.UnicodeScalarView(raw.unicodeScalars.filter { allowed.contains($0) }).prefix(64))
    }
}

/// Receives refresh-exchange classifications that decide whether the stored
/// session is cleared.
public protocol StackAuthRefreshRejectionObserver: Sendable {
    /// The token server rejected the refresh token; the SDK clears the stored
    /// session next, if it still holds that refresh token.
    func stackAuthRefreshTokenRejected(_ rejection: StackAuthRefreshRejection)
    /// A 400/401 arrived with a non-JSON body; the session is kept.
    func stackAuthRefreshNotFromTokenServer(statusCode: Int)
}

/// Process-wide routing of refresh rejections to one observer.
public enum StackAuthRefreshRejectionReporting {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var installed: (any StackAuthRefreshRejectionObserver)?

    /// Installs the observer; `nil` removes it.
    public static func setObserver(_ observer: (any StackAuthRefreshRejectionObserver)?) {
        lock.lock()
        installed = observer
        lock.unlock()
    }

    static var observer: (any StackAuthRefreshRejectionObserver)? {
        lock.lock()
        defer { lock.unlock() }
        return installed
    }
}
