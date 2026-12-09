public import Foundation

/// Thin JSON FFI wrapper for `cloud_move_*` operations (used by SSH chat move targets and session transfer).
public nonisolated struct CloudMoveCore: Sendable {
    public init() {}

    /// One `cloud_move_*` op; nil when the FFI does not answer.
    public func call<Request: Encodable, Reply: Decodable>(_ operation: String, _ request: Request, as: Reply.Type) -> Reply? {
        CloudStartCore().call("cloud_move_" + operation, request, as: Reply.self)
    }
}

/// Answers every redirect with "do not follow" (completion-handler form).
public nonisolated final class CloudRefuseRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    override public init() {}

    public func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                           newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

extension Duration {
    /// Whole milliseconds, rounded down.
    public nonisolated var wholeMilliseconds: Int64 {
        let (seconds, attoseconds) = components
        return seconds * 1000 + attoseconds / 1_000_000_000_000_000
    }
}
